// Two more WKWebpagePreferences switches in an app's WKWebView: globalPrivacyControlEnabled (Sec-GPC) and
// _setNetworkConnectionIntegrityPolicy: (Safari's "advanced tracking and fingerprinting protection":
// link-decoration filtering among others). No rule lists. Prints what the page and the server saw.
import AppKit
import WebKit

let port = CommandLine.arguments[1]
let mode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "none"
final class Delegate: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if mode.contains("gpc") {
            let s = NSSelectorFromString("setGlobalPrivacyControlEnabled:")
            if let m = class_getInstanceMethod(type(of: preferences), s) { typealias F = @convention(c) (AnyObject, Selector, Bool) -> Void; unsafeBitCast(method_getImplementation(m), to: F.self)(preferences, s, true) }
        }
        if mode.contains("integrity") {
            let s = NSSelectorFromString("_setNetworkConnectionIntegrityPolicy:")
            if let m = class_getInstanceMethod(type(of: preferences), s) { typealias F = @convention(c) (AnyObject, Selector, UInt) -> Void; unsafeBitCast(method_getImplementation(m), to: F.self)(preferences, s, 1) }   // _WKWebsiteNetworkConnectionIntegrityPolicyEnabled
        }
        decisionHandler(.allow, preferences)
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = Delegate()
let configuration = WKWebViewConfiguration()
configuration.websiteDataStore = .nonPersistent()
let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
webView.navigationDelegate = delegate
// A cross-site link click is what link-decoration filtering is for: start on one host, navigate to the other by script.
webView.loadHTMLString("<a id=a href='http://127.0.0.1:\(port)/page.html?fbclid=IwAR0abc&gclid=Cj0x&utm_source=news&msclkid=77&mc_eid=5&igshid=9&_hsenc=p2&keep=1'>go</a><script>setTimeout(() => document.getElementById('a').click(), 200)</script>", baseURL: URL(string: "http://localhost:\(port)/start")!)
DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
    webView.evaluateJavaScript("JSON.stringify({url: location.href, gpc: navigator.globalPrivacyControl})") { value, error in
        print("  page:", value ?? "nil", error ?? "")
        exit(0)
    }
}
app.run()
