import AppKit
import WebKit

/// Web Inspector and view-source. The inspector is opened through WebKit SPI
/// (`_inspector`), checked at runtime.
///
/// Like Safari, developer tools are off until the user turns them on (Settings ▸
/// Advanced ▸ Developer tools, or the first ⌥⌘I / Develop menu command, which asks
/// once). An inspectable web view can be read and scripted from outside Kite:
/// Safari's Develop menu lists it, and so does anything else that talks to macOS's
/// web inspector service. So by default no page is inspectable and "Inspect Element"
/// isn't in the context menu; with developer tools on, web pages are, and Kite's own
/// pages (kite://passwords, kite://settings…) still aren't. Debug builds: always on.
@MainActor
enum DevTools {
    static var isEnabled: Bool {
        #if DEBUG
        return true
        #else
        return Preferences.shared.developerTools
        #endif
    }

    /// Whether a web view showing `url` may be inspected from outside.
    static func isInspectable(_ url: URL?, enabled: Bool, debugBuild: Bool) -> Bool {
        debugBuild || (enabled && url?.scheme?.lowercased() != InternalPages.scheme)
    }

    private static var debugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// A new web view, or its page changed (web page ↔ one of Kite's own pages).
    static func apply(to webView: WKWebView) {
        guard #available(macOS 13.3, *) else { return }
        let wanted = isInspectable(webView.url, enabled: isEnabled, debugBuild: debugBuild)
        if webView.isInspectable != wanted { webView.isInspectable = wanted }
    }

    /// The setting changed: every open tab follows at once.
    static func applyToAll() {
        let enabled = isEnabled
        WebEngine.shared.dropSpareWebView()   // made with the old setting
        for tab in (NSApp.delegate as? AppDelegate)?.windows.flatMap(\.model.allTabs) ?? [] {
            guard let webView = tab.webView else { continue }
            let preferences = webView.configuration.preferences
            if preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
                preferences.setValue(enabled, forKey: "developerExtrasEnabled")
            }
            apply(to: webView)
        }
    }

    /// A developer command was used: asks once to turn developer tools on.
    static func ensureEnabled() -> Bool {
        if isEnabled { return true }
        if AppDelegate.isBackground { return false }   // nobody to ask
        let alert = NSAlert()
        alert.messageText = "Turn on developer tools?"
        alert.informativeText = "Web Inspector, Inspect Element and the JavaScript console become available. While they are on, other developer tools on this Mac (such as Safari’s Develop menu) can also inspect the web pages open in Kite. You can turn this off in Settings."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        Preferences.shared.developerTools = true
        applyToAll()
        return true
    }

    private static func inspector(_ webView: WKWebView) -> NSObject? {
        guard ensureEnabled() else { return nil }
        apply(to: webView)
        let selector = NSSelectorFromString("_inspector")
        guard webView.responds(to: selector) else { return nil }
        return webView.perform(selector)?.takeUnretainedValue() as? NSObject
    }

    private static func send(_ name: String, to webView: WKWebView) -> Bool {
        guard let inspector = inspector(webView) else { return false }
        let selector = NSSelectorFromString(name)
        guard inspector.responds(to: selector) else { return false }
        inspector.perform(selector)
        return true
    }

    static var isSupported: Bool { WKWebView.instancesRespond(to: NSSelectorFromString("_inspector")) }

    /// Is the Web Inspector of `webView` open? (It belongs to the web view: replacing the view closes it.)
    static func isInspectorOpen(_ webView: WKWebView) -> Bool {
        if let chromium = webView as? ChromiumWebView { return ChromiumDevTools.isOpen(chromium) }
        let selector = NSSelectorFromString("_inspector")
        guard webView.responds(to: selector),
              let inspector = webView.perform(selector)?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: NSSelectorFromString("isVisible")) else { return false }
        return inspector.value(forKey: "isVisible") as? Bool ?? false
    }

    /// ⌥⌘I
    static func toggleInspector(_ webView: WKWebView) {
        if let chromium = webView as? ChromiumWebView { ChromiumDevTools.toggle(chromium); return }
        if let inspector = inspector(webView), inspector.responds(to: NSSelectorFromString("isVisible")),
           (inspector.value(forKey: "isVisible") as? Bool) == true {
            _ = send("close", to: webView)
        } else {
            _ = send("show", to: webView)
        }
    }

    /// ⌥⌘C: element picker.
    static func inspectElement(_ webView: WKWebView) {
        if let chromium = webView as? ChromiumWebView { ChromiumDevTools.show(chromium, panel: "elements"); return }
        _ = send("show", to: webView)
        _ = send("toggleElementSelection", to: webView)
    }

    /// ⌥⌘J
    static func showConsole(_ webView: WKWebView) {
        if let chromium = webView as? ChromiumWebView { ChromiumDevTools.show(chromium, panel: "console"); return }
        if !send("showConsole", to: webView) { _ = send("show", to: webView) }
    }

    // MARK: View source

    static func sourceURL(for url: URL) -> URL? {
        var components = URLComponents()
        components.scheme = InternalPages.scheme
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        return components.url
    }

    /// `view-source:https://…` typed in the address bar.
    static func resolveTyped(_ text: String) -> URL? {
        guard text.lowercased().hasPrefix("view-source:") else { return nil }
        let rest = String(text.dropFirst("view-source:".count)).trimmingCharacters(in: .whitespaces)
        let target = rest.contains("://") ? URL(string: rest) : URL(string: "https://" + rest)
        return target.flatMap(sourceURL)
    }

    /// ⌥⌘U: kite://source?url=… in a new tab next to the page.
    static func viewSource(of webView: WKWebView) {
        guard let url = webView.url, url.scheme == "http" || url.scheme == "https" || url.scheme == "file",
              let source = sourceURL(for: url),
              let tab = Features.tab(for: webView), let model = tab.owner else { NSSound.beep(); return }
        // A Peek tab is not in the model: the new tab goes next to the page it covers.
        model.newTab(url: source, select: true, after: model.allTabs.contains(tab) ? tab : model.selectedTab)
    }
}

/// Fetches a page's HTML for view-source and "Save As… HTML", with the cookies
/// of the store the page lives in (the profile's, or a private window's).
/// Nothing is cached or stored: the session is ephemeral and sets no cookies.
@MainActor
enum SourceFetcher {
    nonisolated static let limit = 8 << 20

    struct Result {
        var text: String
        var status: Int
        var mime: String
        var finalURL: URL
        var truncated: Bool
        /// The bytes `text` was decoded from (at most `limit`): Save As writes these, so a
        /// page in another charset keeps the encoding its own <meta charset> declares.
        var raw = Data()
    }

    /// Strips manually attached Cookie headers if an HTTP redirect changes origin or downgrades HTTPS -> HTTP.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var next = request
            let old = task.currentRequest?.url, new = request.url
            if old?.scheme?.lowercased() != new?.scheme?.lowercased()
                || old?.host?.lowercased() != new?.host?.lowercased()
                || old?.port != new?.port {
                next.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            completionHandler(next)
        }
    }

    private static let redirectGuard = RedirectGuard()

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: redirectGuard, delegateQueue: nil)
    }()

    /// `dataStore`: the calling page's (`webView.configuration.websiteDataStore`),
    /// so a private tab never sends or reads the profile's cookies.
    static func fetch(_ url: URL, dataStore: WKWebsiteDataStore, completion: @escaping @MainActor (Result?, String?) -> Void) {
        if url.isFileURL {
            // Only regular files (never FIFOs/devices), and only the first `limit` bytes, off the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let read: (Data, Bool)? = {
                    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                          let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                    defer { try? handle.close() }
                    guard let data = try? handle.read(upToCount: limit + 1) else { return nil }
                    return (data.prefix(limit), data.count > limit)
                }()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let (data, truncated) = read else { completion(nil, "Couldn’t read the file"); return }
                        completion(Result(text: String(decoding: data, as: UTF8.self), status: 200, mime: "text/html",
                                          finalURL: url, truncated: truncated, raw: Data(data)), nil)
                    }
                }
            }
            return
        }
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { completion(nil, "Unsupported URL"); return }
        dataStore.httpCookieStore.getAllCookies { cookies in
            var request = URLRequest(url: url)
            let now = Date()
            let path = url.path.isEmpty ? "/" : url.path
            let matching = cookies.filter { cookie in
                guard let host = url.host?.lowercased(),
                      cookie.expiresDate.map({ $0 > now }) ?? true else { return false }
                let domain = cookie.domain.lowercased()
                let hostMatch = domain.hasPrefix(".") ? (host == String(domain.dropFirst()) || host.hasSuffix(domain)) : host == domain
                let cp = cookie.path.isEmpty ? "/" : cookie.path
                let pathMatch = path == cp || (cp.hasSuffix("/") ? path.hasPrefix(cp) : path.hasPrefix(cp + "/"))
                return hostMatch && pathMatch && (!cookie.isSecure || scheme == "https")
            }
            for (key, value) in HTTPCookie.requestHeaderFields(with: matching) { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let session = self.session, prepared = request
            Task.detached(priority: .userInitiated) {
                // Read at most `limit` bytes: view-source (or Save As HTML) of a tab showing a
                // video or a huge file would otherwise hold the whole body in memory.
                var payload: (String, Int, String, URL, Bool, Data)?
                var message: String?
                do {
                    let (bytes, response) = try await session.bytes(for: prepared)
                    let http = response as? HTTPURLResponse
                    var data = Data()
                    data.reserveCapacity(Int(min(max(response.expectedContentLength, 0), Int64(limit))))
                    var truncated = false
                    for try await byte in bytes {
                        if data.count == limit { truncated = true; bytes.task.cancel(); break }
                        data.append(byte)
                    }
                    let encoding = http?.textEncodingName.map {
                        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringConvertIANACharSetNameToEncoding($0 as CFString)))
                    }
                    let text = encoding.flatMap { String(data: data, encoding: $0) } ?? String(decoding: data, as: UTF8.self)
                    payload = (text, http?.statusCode ?? 200, http?.mimeType ?? "", response.url ?? url, truncated, data)
                } catch {
                    message = error.localizedDescription
                }
                let result = payload, failure = message
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let payload = result else { completion(nil, failure ?? "No data"); return }
                        completion(Result(text: payload.0, status: payload.1, mime: payload.2, finalURL: payload.3,
                                          truncated: payload.4, raw: payload.5), nil)
                    }
                }
            }
        }
    }

    private static var userAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(WebEngine.applicationName)"
    }
}
