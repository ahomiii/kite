import Foundation
import WebKit

/// The device's side: the profile's cookie jar and site storage. `WebKitLocalStore` is the
/// real one (macOS and iOS); tests can supply their own.
@MainActor
public protocol LoginSyncLocalStore: AnyObject {
    /// Called (on the main actor) whenever the jar changed, for whatever reason.
    var onCookiesChanged: (() -> Void)? { get set }
    func allCookies() async -> [HTTPCookie]
    func setCookies(_ cookies: [HTTPCookie]) async
    func deleteCookies(_ cookies: [HTTPCookie]) async
    /// An origin's localStorage ("https://example.com"); nil when it couldn't be read.
    func readStorage(origin: String) async -> [String: String]?
    /// Sets and removes items of an origin's localStorage; false when it couldn't be written.
    func writeStorage(origin: String, set: [String: String], remove: [String]) async -> Bool
}

/// The cookies and localStorage of one persistent `WKWebsiteDataStore`.
@MainActor
public final class WebKitLocalStore: NSObject, LoginSyncLocalStore, WKHTTPCookieStoreObserver {
    public let dataStore: WKWebsiteDataStore
    public var onCookiesChanged: (() -> Void)?
    private lazy var storagePage = OriginStoragePage(dataStore: dataStore)
    private var observing = false

    public init(dataStore: WKWebsiteDataStore) {
        self.dataStore = dataStore
        super.init()
    }

    public func startObserving() {
        guard !observing else { return }
        observing = true
        dataStore.httpCookieStore.add(self)
    }

    public func stopObserving() {
        guard observing else { return }
        observing = false
        dataStore.httpCookieStore.remove(self)
    }

    public nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated { onCookiesChanged?() }
    }

    public func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    public func setCookies(_ cookies: [HTTPCookie]) async {
        let store = dataStore.httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.setCookie(cookie) { continuation.resume() }
            }
        }
    }

    public func deleteCookies(_ cookies: [HTTPCookie]) async {
        let store = dataStore.httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.delete(cookie) { continuation.resume() }
            }
        }
    }

    public func readStorage(origin: String) async -> [String: String]? {
        await storagePage.run(origin: origin, script: """
            const out = Object.create(null);
            for (let i = 0; i < localStorage.length; i++) {
              const k = localStorage.key(i);
              const v = k === null ? null : localStorage.getItem(k);
              if (v !== null) out[k] = v;
            }
            return out;
            """, arguments: [:]) as? [String: String]
    }

    public func writeStorage(origin: String, set: [String: String], remove: [String]) async -> Bool {
        let result = await storagePage.run(origin: origin, script: """
            for (const k of remove) localStorage.removeItem(k);
            for (const [k, v] of Object.entries(items)) localStorage.setItem(k, v);
            return true;
            """, arguments: ["items": set, "remove": remove])
        return (result as? Bool) == true
    }
}

/// localStorage of any origin without loading the site: an empty document with that origin
/// (`loadHTMLString` with the origin as base URL, so nothing goes over the network) in a bare,
/// hidden web view on the profile's data store, with no page scripts. One origin at a time;
/// the web view is dropped after a few idle seconds.
@MainActor
final class OriginStoragePage: NSObject, WKNavigationDelegate {
    private let dataStore: WKWebsiteDataStore
    private var webView: WKWebView?
    private var loadedOrigin: String?
    private var loadWaiter: CheckedContinuation<Bool, Never>?
    /// The load `loadWaiter` waits for. Callbacks of an earlier load (one that timed out, then
    /// was cancelled by the next origin's load) must not finish this one: a late "finished" would
    /// run the script in the previous origin's document (its localStorage read or written as this
    /// origin's), and a late "cancelled" would fail it.
    private var loadNavigation: WKNavigation?
    private var loadGeneration: UInt64 = 0
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var idleDrop: DispatchWorkItem?

    init(dataStore: WKWebsiteDataStore) {
        self.dataStore = dataStore
        super.init()
    }

    func run(origin: String, script: String, arguments: [String: Any]) async -> Any? {
        guard let base = URL(string: origin + "/"), let scheme = base.scheme?.lowercased(),
              scheme == "https" || scheme == "http", base.host != nil else { return nil }
        if busy { await withCheckedContinuation { queue.append($0) } }
        else { busy = true }
        defer {
            if queue.isEmpty {
                busy = false
                scheduleDrop()
            } else {
                queue.removeFirst().resume()
            }
        }
        idleDrop?.cancel()
        let webView = self.webView ?? makeWebView()
        if loadedOrigin != origin {
            loadedOrigin = nil
            loadGeneration &+= 1
            let gen = loadGeneration
            let loaded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                loadWaiter = continuation
                loadNavigation = webView.loadHTMLString("<!doctype html><meta charset=\"utf-8\"><title></title>", baseURL: base)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.loadGeneration == gen else { return }
                        self.finishLoad(false)
                    }
                }
            }
            guard loaded else { return nil }
            loadedOrigin = origin
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            var done = false
            webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                guard !done else { return }
                done = true
                switch result {
                case .success(let value): continuation.resume(returning: value)
                case .failure: continuation.resume(returning: nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                guard !done else { return }
                done = true
                continuation.resume(returning: nil)
            }
        }
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 16, height: 16), configuration: configuration)
        webView.navigationDelegate = self
        self.webView = webView
        return webView
    }

    private func finishLoad(_ ok: Bool) {
        guard let waiter = loadWaiter else { return }
        loadWaiter = nil
        loadNavigation = nil
        waiter.resume(returning: ok)
    }

    private func scheduleDrop() {
        idleDrop?.cancel()
        let drop = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.busy else { return }
                self.webView?.navigationDelegate = nil
                self.webView = nil
                self.loadedOrigin = nil
            }
        }
        idleDrop = drop
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: drop)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { if navigation === loadNavigation { finishLoad(true) } }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { if navigation === loadNavigation { finishLoad(false) } }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { if navigation === loadNavigation { finishLoad(false) } }
    }
}
