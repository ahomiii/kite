// Do WebKit's `redirect` and `modify-headers` content-rule actions work in an app's WKWebView when the page's
// WKWebpagePreferences carry _activeContentRuleListActionPatterns (SPI)? Prints what the page and the server saw.
import AppKit
import WebKit

let port = CommandLine.arguments[1]
let withPatterns = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "patterns"
let rules = """
[{"trigger":{"url-filter":"[?&]fbclid="},"action":{"type":"redirect","redirect":{"transform":{"query-transform":{"remove-parameters":["fbclid","utm_source"]}}}}},
 {"trigger":{"url-filter":"/ads\\\\.js"},"action":{"type":"redirect","redirect":{"extension-path":"/stubs/noop.js"}}},
 {"trigger":{"url-filter":"/gpt/pubads\\\\.js"},"action":{"type":"redirect","redirect":{"url":"data:text/javascript,window.results.gpt%3D'STUB from data URL'%3B"}}},
 {"trigger":{"url-filter":"/hdr"},"action":{"type":"modify-headers","priority":1,"request-headers":[{"operation":"set","header":"X-Test","value":"from-rule"}]}}]
"""
final class Stub: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let body = Data("window.results.ads='STUB from scheme handler';".utf8)
        task.didReceive(HTTPURLResponse(url: task.request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/javascript", "Access-Control-Allow-Origin": "*"])!)
        task.didReceive(body); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
final class Delegate: NSObject, WKNavigationDelegate {
    var patterns: NSDictionary?
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if let patterns { preferences.perform(NSSelectorFromString("_setActiveContentRuleListActionPatterns:"), with: patterns) }
        decisionHandler(.allow, preferences)
    }
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func ruleAction(_ webView: WKWebView, identifier: String, action: NSObject, url: URL) {
        let flags = ["blockedLoad", "redirected", "modifiedHeaders"].filter { (action.value(forKey: $0) as? Bool) == true }
        print("  rule action:", flags.joined(separator: "+"), url.absoluteString)
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let store = WKContentRuleListStore(url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("redirect-test-\(getpid())"))!
let delegate = Delegate()
store.compileContentRuleList(forIdentifier: "test", encodedContentRuleList: rules) { list, error in
    guard let list else { print("compile error", error!); exit(1) }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.setURLSchemeHandler(Stub(), forURLScheme: "kite-stub")
    let controller = configuration.userContentController
    let add = NSSelectorFromString("_addContentRuleList:extensionBaseURL:")
    if controller.responds(to: add) { controller.perform(add, with: list, with: URL(string: "kite-stub://resources/")!) } else { controller.add(list) }
    if withPatterns { delegate.patterns = ["test": Set(["*://*/*"])] as NSDictionary }
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    webView.navigationDelegate = delegate
    let page = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "page.html?fbclid=abc&keep=1"
    if CommandLine.arguments.contains("bypasscsp") {
        configuration.processPool.perform(NSSelectorFromString("_registerURLSchemeAsBypassingContentSecurityPolicy:"), with: "kite-stub")
    }
    webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(page)")!))
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        webView.evaluateJavaScript("JSON.stringify(Object.assign({url: location.href}, window.results))") { value, error in
            print("  page:", value ?? "nil", error ?? "")
            exit(0)
        }
    }
    _ = Unmanaged.passRetained(webView)
}
app.run()
