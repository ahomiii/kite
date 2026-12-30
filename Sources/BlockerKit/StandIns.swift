import Foundation
import WebKit

/// Stand-in resources for `$redirect=` rules (uBlock Origin's "web accessible resources"):
/// instead of blocking an ad script outright (which makes pages that call into it throw,
/// and fires `onerror` handlers that anti-adblock scripts listen for), WebKit answers the
/// request with a harmless resource of the same type, as uBlock Origin and Brave do.
///
/// How it reaches pages: the converter turns each `$redirect=<resource>` rule into a WebKit
/// `redirect` action with `"extension-path": "/<file>"` (`ActiveRules`), the lists are added
/// to each tab with `-[WKUserContentController _addContentRuleList:extensionBaseURL:]` and a
/// base URL of this scheme, and `StandInSchemeHandler` answers those URLs from memory. The
/// host of the base URL is random per launch, so a page cannot probe for the scheme to tell
/// Kite apart without first being served a stand-in. WebKit applies `redirect` actions only
/// for lists the page's `WKWebpagePreferences._activeContentRuleListActionPatterns` names
/// (`ContentBlocker.prepare(_:for:in:)`); without those SPIs the same rules fall back to a
/// plain block (the block rule follows the redirect in the list).
///
/// Measured on macOS 27 (`docs/performance.md`, BlockerKit README): works for scripts,
/// images, `fetch` / XHR (CORS: the response allows any origin), in cross-site frames, on
/// https pages and under a strict CSP.
enum StandIn {
    static let scheme = "blockerkit-resource"

    struct Resource: Sendable {
        let file: String
        let mime: String
        let body: Body
    }

    enum Body: Sendable {
        case text(String)
        case base64(String)
        /// AdGuard scriptlets (corelibs) run as the stand-in script: (name, arguments) each.
        case scriptlets([(String, [String])])
        /// A file of the `Blocker` resources, as shipped (`standins/…`: vendored stubs such as
        /// Firefox's SmartBlock shims, MPL-2.0, kept as their own files).
        case file(String)
    }

    static let resources: [Resource] = [
        Resource(file: "noop.js", mime: "text/javascript", body: .text("(function(){})();")),
        Resource(file: "noop.txt", mime: "text/plain", body: .text("")),
        Resource(file: "noop.css", mime: "text/css", body: .text("")),
        Resource(file: "noop.html", mime: "text/html", body: .text("<!DOCTYPE html><html><head></head><body></body></html>")),
        Resource(file: "noop.json", mime: "application/json", body: .text("{}")),
        Resource(file: "1x1.gif", mime: "image/gif", body: .base64("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")),
        Resource(file: "2x2.png", mime: "image/png",
                 body: .base64("iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAC0lEQVR42mNgQAcAABIAAeRVjecAAAAASUVORK5CYII=")),
        Resource(file: "3x2.png", mime: "image/png",
                 body: .base64("iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAYAAACddGYaAAAAC0lEQVR42mNgwAUAABoAAS+Yl6YAAAAASUVORK5CYII=")),
        Resource(file: "32x32.png", mime: "image/png",
                 body: .base64("iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAGklEQVR42u3BAQEAAACCIP+vbkhAAQAAAO8GECAAAcm1w7EAAAAASUVORK5CYII=")),
        Resource(file: "noop-vast2.xml", mime: "text/xml", body: .text(#"<?xml version="1.0" encoding="UTF-8"?><VAST version="2.0"></VAST>"#)),
        Resource(file: "noop-vast3.xml", mime: "text/xml", body: .text(#"<?xml version="1.0" encoding="UTF-8"?><VAST version="3.0"></VAST>"#)),
        Resource(file: "noop-vast4.xml", mime: "text/xml", body: .text(#"<?xml version="1.0" encoding="UTF-8"?><VAST version="4.0"></VAST>"#)),
        Resource(file: "noop-vmap1.xml", mime: "text/xml",
                 body: .text(#"<?xml version="1.0" encoding="UTF-8"?><vmap:VMAP xmlns:vmap="http://www.iab.net/videosuite/vmap" version="1.0"></vmap:VMAP>"#)),
        Resource(file: "google-ima.js", mime: "text/javascript", body: .scriptlets([("google-ima3", [])])),
        Resource(file: "googletagservices_gpt.js", mime: "text/javascript", body: .scriptlets([("googletagservices-gpt", [])])),
        Resource(file: "googlesyndication_adsbygoogle.js", mime: "text/javascript", body: .scriptlets([("googlesyndication-adsbygoogle", [])])),
        Resource(file: "googletagmanager_gtm.js", mime: "text/javascript", body: .scriptlets([("googletagmanager-gtm", [])])),
        Resource(file: "google-analytics_analytics.js", mime: "text/javascript", body: .scriptlets([("google-analytics", [])])),
        Resource(file: "google-analytics_ga.js", mime: "text/javascript", body: .scriptlets([("google-analytics-ga", [])])),
        Resource(file: "amazon_apstag.js", mime: "text/javascript", body: .scriptlets([("amazon-apstag", [])])),
        Resource(file: "scorecardresearch_beacon.js", mime: "text/javascript", body: .scriptlets([("scorecardresearch-beacon", [])])),
        Resource(file: "fingerprint2.js", mime: "text/javascript", body: .scriptlets([("fingerprintjs2", [])])),
        Resource(file: "fingerprint3.js", mime: "text/javascript", body: .scriptlets([("fingerprintjs3", [])])),
        Resource(file: "nofab.js", mime: "text/javascript", body: .scriptlets([("prevent-fab-3.2.0", [])])),
        Resource(file: "nobab.js", mime: "text/javascript", body: .scriptlets([("prevent-bab", [])])),
        Resource(file: "popads.js", mime: "text/javascript", body: .scriptlets([("prevent-popads-net", [])])),
        Resource(file: "prebid-ads.js", mime: "text/javascript",
                 body: .scriptlets([("set-constant", ["canRunAds", "true"]), ("set-constant", ["isAdBlockActive", "false"])])),
        Resource(file: "doubleclick_instream_ad_status.js", mime: "text/javascript",
                 body: .scriptlets([("set-constant", ["google_ad_status", "1"])])),
        // Firefox's Optimizely shim (bug 1714431): `window.optimizely` with `get` / `push` and empty
        // state, so pages that call into it without a guard keep running. It makes no request.
        Resource(file: "optimizely.js", mime: "text/javascript", body: .file("standins/optimizely.js")),
    ]

    /// uBlock Origin's resource names and aliases → stand-in file. Media (`noopmp3-0.1s`,
    /// `noopmp4-1s`) has none: those rules keep blocking, as before.
    static let aliases: [String: String] = {
        var table: [String: String] = [:]
        func add(_ file: String, _ names: [String]) { for name in names + [file] { table[name] = file } }
        add("noop.js", ["noopjs", "noop.js"])
        add("noop.txt", ["nooptext", "noop.txt", "empty"])
        add("noop.css", ["noopcss", "noop.css"])
        add("noop.html", ["noopframe", "noop.html"])
        add("noop.json", ["noopjson", "noop.json"])
        add("1x1.gif", ["1x1.gif", "1x1-transparent.gif"])
        add("2x2.png", ["2x2.png", "2x2-transparent.png"])
        add("3x2.png", ["3x2.png", "3x2-transparent.png"])
        add("32x32.png", ["32x32.png", "32x32-transparent.png"])
        add("noop-vast2.xml", ["noopvast-2.0", "noop-vast2.xml"])
        add("noop-vast3.xml", ["noopvast-3.0", "noop-vast3.xml"])
        add("noop-vast4.xml", ["noopvast-4.0", "noop-vast4.xml"])
        add("noop-vmap1.xml", ["noopvmap-1.0", "noop-vmap1.xml"])
        add("google-ima.js", ["google-ima.js", "google-ima3"])
        add("googletagservices_gpt.js", ["googletagservices_gpt.js", "googletagservices-gpt", "googletagservices.com/gpt.js"])
        add("googlesyndication_adsbygoogle.js", ["googlesyndication_adsbygoogle.js", "googlesyndication-adsbygoogle",
                                                 "googlesyndication.com/adsbygoogle.js"])
        add("googletagmanager_gtm.js", ["googletagmanager_gtm.js", "googletagmanager-gtm", "googletagmanager.com/gtm.js"])
        add("google-analytics_analytics.js", ["google-analytics_analytics.js", "google-analytics.com/analytics.js"])
        add("google-analytics_ga.js", ["google-analytics_ga.js", "google-analytics.com/ga.js"])
        add("amazon_apstag.js", ["amazon_apstag.js", "amazon-apstag"])
        add("scorecardresearch_beacon.js", ["scorecardresearch_beacon.js", "scorecardresearch.com/beacon.js"])
        add("fingerprint2.js", ["fingerprint2.js"])
        add("fingerprint3.js", ["fingerprint3.js"])
        add("nofab.js", ["nofab.js", "fuckadblock.js-3.2.0"])
        add("nobab.js", ["nobab.js"])
        add("popads.js", ["popads.js", "popads.net.js"])
        add("prebid-ads.js", ["prebid-ads.js"])
        add("doubleclick_instream_ad_status.js", ["doubleclick_instream_ad_status.js", "doubleclick.net/instream/ad_status.js"])
        add("optimizely.js", ["optimizely.js", "optimizely"])
        return table
    }()

    /// The stand-in file for a uBO resource name (`noopjs`, `google-ima.js:5` …), nil when there is none.
    static func file(for resource: String) -> String? {
        let name = resource.split(separator: ":", maxSplits: 1).first.map(String.init) ?? resource
        return aliases[name]
    }

    static func resource(file: String) -> Resource? { resources.first { $0.file == file } }

    /// The bytes a stand-in URL answers with (`library` supplies scriptlet code).
    static func response(path: String, library: ScriptLibrary?) -> (mime: String, body: Data)? {
        let file = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let resource = resource(file: file) else { return nil }
        switch resource.body {
        case .text(let text): return (resource.mime, Data(text.utf8))
        case .base64(let text): return Data(base64Encoded: text).map { (resource.mime, $0) }
        case .file(let name): return library?.resourceFile(name).map { (resource.mime, $0) }
        case .scriptlets(let calls):
            guard let library else { return nil }
            var parts: [String] = []
            for (name, arguments) in calls {
                guard let code = library.scriptletFunction(named: name) else { continue }
                let source = "{\"name\":\(InjectionBuilder.literal(name)),\"args\":\(InjectionBuilder.literal(arguments)),"
                    + "\"engine\":\"safari-extension\",\"version\":\(InjectionBuilder.literal(library.scriptletsVersion)),\"verbose\":false}"
                parts.append("try { (\(code))(\(source), \(InjectionBuilder.literal(arguments))); } catch (e) {}")
            }
            guard !parts.isEmpty else { return nil }
            return (resource.mime, Data("(() => {\n\(parts.joined(separator: "\n"))\n})();".utf8))
        }
    }
}

/// Answers `blockerkit-resource://<launch token>/<file>` with a stand-in (`StandIn`).
/// Anything else (another host, an unknown file) fails like a blocked load.
final class StandInSchemeHandler: NSObject, WKURLSchemeHandler {
    let token: String
    let library: @MainActor () -> ScriptLibrary?

    init(token: String, library: @escaping @MainActor () -> ScriptLibrary?) {
        self.token = token
        self.library = library
    }

    @MainActor
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == token,
              let (mime, body) = StandIn.response(path: url.path, library: library()) else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let headers = ["Content-Type": mime, "Content-Length": "\(body.count)", "Access-Control-Allow-Origin": "*",
                       "Cache-Control": "no-store"]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    @MainActor
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// WebKit's "active" rule-list actions (`redirect`, `modify-headers`) for an app's web views:
/// two SPIs since macOS 13, both feature-checked. Without either, nothing changes: the
/// lists' redirect rules stay inert and the block rules after them decide.
enum ActiveActions {
    static let patternsSelector = NSSelectorFromString("_setActiveContentRuleListActionPatterns:")
    static let addWithBaseURLSelector = NSSelectorFromString("_addContentRuleList:extensionBaseURL:")

    /// Both SPIs exist on this WebKit.
    static let available: Bool = WKWebpagePreferences.instancesRespond(to: patternsSelector)
        && WKUserContentController.instancesRespond(to: addWithBaseURLSelector)

    /// The random host of this launch's stand-in URLs.
    static let token: String = (0..<4).map { _ in String(format: "%04x", UInt16.random(in: 0...UInt16.max)) }.joined()

    static var baseURL: URL { URL(string: "\(StandIn.scheme)://\(token)/")! }

    /// Lets WebKit apply the redirect / modify-headers actions of `identifiers` in the page
    /// (or frame) that `preferences` belong to, for any http(s) URL.
    /// Patterns the app set for its own lists in the same navigation are kept.
    @MainActor
    static func allow(_ identifiers: [String], in preferences: WKWebpagePreferences) {
        guard available, !identifiers.isEmpty else { return }
        let any: NSSet = ["*://*/*"]
        let patterns = NSMutableDictionary()
        if preferences.responds(to: patternsGetter),
           let current = preferences.perform(patternsGetter)?.takeUnretainedValue() as? NSDictionary {
            patterns.addEntries(from: current as! [AnyHashable: Any])
        }
        for identifier in identifiers { patterns[identifier] = any }
        preferences.perform(patternsSelector, with: patterns)
    }

    static let patternsGetter = NSSelectorFromString("_activeContentRuleListActionPatterns")

    /// Adds a list so that its `extension-path` redirects resolve to the stand-ins.
    @MainActor
    static func add(_ list: WKContentRuleList, to controller: WKUserContentController) {
        if available {
            controller.perform(addWithBaseURLSelector, with: list, with: baseURL)
        } else {
            controller.add(list)
        }
    }
}
