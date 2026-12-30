import AppKit
import BlockerKit
import WebKit

#if DEBUG || KITE_BENCH
/// Research scenario (`KITE_BENCH=1 KITE_BENCH_SCENARIO=research`, see
/// scripts/research/xb): an outside driver interleaves Kite with other browsers load by
/// load, so Kite takes commands instead of running a fixed list. Commands are lines
/// written to the FIFO at `KITE_BENCH_CMD` (tab-separated):
///
///   load <id> <url>            navigate the selected tab; replies when the navigation
///                              finished (or failed / 45 s), with the UI process's own
///                              timeline of it and every content-rule-list action
///   js <id> <file>             run the file's JavaScript (an async function body that
///                              returns a string) in the page world; replies with the result
///   actions <id>               the rule-list actions since the last `load`, so far
///   quit
///
/// Replies are `result\t<json>` lines in the bench log. `KITE_BENCH_INIT_JS=<file>` adds a
/// document-start page-world script to every main frame (WebEngine), e.g. a larger
/// Resource Timing buffer. Inert outside bench mode.
@MainActor
enum BenchResearch {
    static let enabled = Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_SCENARIO"] == "research"

    /// Document-start script for every main frame, or nil.
    static let initScript: String? = {
        guard Bench.enabled, let path = ProcessInfo.processInfo.environment["KITE_BENCH_INIT_JS"] else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }()

    private static var start = 0.0
    private static var events: [[Any]] = []
    private static var actions: [[Any]] = []
    private static var waiter: CheckedContinuation<String, Never>?
    private static weak var webView: WKWebView?

    /// `KITE_BENCH_DUMP_SCRIPTS=<file>`: the page scripts and style sheets the last finished page had, as JSON
    /// (scripts/bench-frames.sh measures them one by one in a bare web view).
    static func dumpScripts(_ view: WKWebView) {
        guard Bench.enabled, let path = ProcessInfo.processInfo.environment["KITE_BENCH_DUMP_SCRIPTS"] else { return }
        let controller = view.configuration.userContentController
        let scripts = controller.userScripts.map { script -> [String: Any] in
            let world = script.value(forKey: "_contentWorld") as? WKContentWorld
            return ["source": script.source, "time": script.injectionTime.rawValue, "main": script.isForMainFrameOnly,
                    "world": world === WKContentWorld.page ? "page" : world?.name ?? "?"]
        }
        let sheets = (controller.value(forKey: "_userStyleSheets") as? [NSObject] ?? []).compactMap { $0.value(forKey: "source") as? String }
        // What a frame of common elements, without a listed id or class, gets from generic hiding.
        let selectors = ContentBlocker.shared.debugGenericSelectors(url: URL(string: "https://example.com/")!, tokens: ["div", "a", "p", "span", "img"].map { "<" + $0 }) ?? []
        let generic = selectors.map { $0 + "{display:none!important}" }.joined(separator: "\n")
        guard let data = try? JSONSerialization.data(withJSONObject: ["scripts": scripts, "styles": sheets, "generic": generic]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    /// TabWebDelegate: a navigation milestone of `webView` (only the tab under test counts).
    static func event(_ name: String, _ view: WKWebView, _ detail: String = "") {
        guard enabled, view === webView else { return }
        events.append([name, (now() - start).rounded(toPlaces: 1), detail])
    }

    /// TabWebDelegate: a content rule list acted on a request of `webView`.
    static func ruleListAction(_ view: WKWebView, identifier: String, action: NSObject, url: URL) {
        guard enabled, view === webView else { return }
        var kinds: [String] = []
        for key in ["blockedLoad", "blockedCookies", "madeHTTPS", "redirected", "modifiedHeaders"]
        where (action.value(forKey: key) as? Bool) == true { kinds.append(key) }
        actions.append([(now() - start).rounded(toPlaces: 1), identifier, kinds.joined(separator: "+"), url.absoluteString])
    }

    static func navigationEnded(_ view: WKWebView, error: Error?) {
        guard enabled, view === webView else { return }
        let failure = error as NSError?
        if let failure, failure.code == NSURLErrorCancelled || (failure.domain == "WebKitErrorDomain" && failure.code == 102) { return }
        event(failure == nil ? "finish" : "fail", view, failure.map { "\($0.domain) \($0.code)" } ?? "")
        waiter?.resume(returning: failure == nil ? "ok" : "failed")
        waiter = nil
    }

    static func run(_ controller: BrowserWindowController) async {
        guard let path = ProcessInfo.processInfo.environment["KITE_BENCH_CMD"] else { return }
        let lines = AsyncStream<String> { continuation in
            Thread.detachNewThread {
                // O_RDWR: the FIFO never reports end-of-file between writers.
                guard let file = fopen(path, "r+") else { continuation.finish(); return }
                var buffer = [CChar](repeating: 0, count: 1 << 16)
                while fgets(&buffer, Int32(buffer.count), file) != nil {
                    continuation.yield(String(cString: buffer).trimmingCharacters(in: .newlines))
                }
                continuation.finish()
            }
        }
        result(["metric": "ready"])
        for await line in lines {
            let parts = line.components(separatedBy: "\t")
            guard let command = parts.first, let tab = controller.model.selectedTab else { continue }
            let id = parts.count > 1 ? parts[1] : ""
            switch command {
            case "load":
                guard parts.count > 2, let url = URL(string: parts[2]) else { continue }
                events = []; actions = []
                start = now()
                controller.open(url)   // the address bar's path: shows the web view in the window
                if tab.webView == nil { for _ in 0..<100 where tab.webView == nil { try? await Task.sleep(nanoseconds: 5_000_000) } }
                webView = tab.webView
                if let view = tab.webView { WebKitPrivate.setPageMuted(view, true) }   // silent, always
                let outcome: String = await withCheckedContinuation { continuation in
                    waiter = continuation
                    let token = start
                    DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
                        MainActor.assumeIsolated {
                            guard token == start, let pending = waiter else { return }
                            waiter = nil
                            pending.resume(returning: "timeout")
                        }
                    }
                }
                result(["metric": "load", "id": id, "url": url.absoluteString, "outcome": outcome, "ms": now() - start,
                        "final": tab.webView?.url?.absoluteString ?? "", "events": events, "view": viewState(tab.webView)])
            case "actions":
                result(["metric": "actions", "id": id, "actions": actions])
            case "js":
                guard parts.count > 2, let body = try? String(contentsOfFile: parts[2], encoding: .utf8), let view = tab.webView else { continue }
                var value = ""
                do {
                    let out = try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
                    value = (out as? String) ?? String(describing: out ?? "null")
                } catch { value = "ERROR \(error.localizedDescription)" }
                result(["metric": "js", "id": id, "value": value])
            case "quit":
                NSApp.terminate(nil)
            default: break
            }
        }
    }

    /// What WebKit derives the page's visibility from.
    private static func viewState(_ view: WKWebView?) -> [String: Any] {
        guard let view else { return [:] }
        let window = view.window
        var state: [String: Any] = ["window": window != nil, "windowVisible": window?.isVisible ?? false,
                                    "occlusionVisible": window?.occlusionState.contains(.visible) ?? false,
                                    "activeSpace": window?.isOnActiveSpace ?? false, "viewHidden": view.isHiddenOrHasHiddenAncestor,
                                    "appHidden": NSApp.isHidden, "appActive": NSApp.isActive, "key": window?.isKeyWindow ?? false,
                                    "screens": NSScreen.screens.count, "frame": window.map { NSStringFromRect($0.frame) } ?? ""]
        let selector = NSSelectorFromString("_windowOcclusionDetectionEnabled")
        if view.responds(to: selector) { state["occlusionDetection"] = (view.value(forKey: "_windowOcclusionDetectionEnabled") as? Bool) ?? false }
        return state
    }

    private static func result(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        Bench.writeLine("result\t" + String(decoding: data, as: UTF8.self))
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10.0, Double(places))
        return (self * scale).rounded() / scale
    }
}
#else
@MainActor
enum BenchResearch {
    static let enabled = false
    static let initScript: String? = nil
    static func event(_ name: String, _ view: WKWebView, _ detail: String = "") {}
    static func ruleListAction(_ view: WKWebView, identifier: String, action: NSObject, url: URL) {}
    static func navigationEnded(_ view: WKWebView, error: Error?) {}
    static func dumpScripts(_ view: WKWebView) {}
}
#endif
