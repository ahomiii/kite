import UIKit
import WebKit

/// Warms the connection (DNS, TCP, TLS) for a navigation the user is about to make, ported
/// from the Mac app (Sources/Kite/Web/Preconnect.swift, measured there: time to first byte
/// 99 → 55 ms median on 18 real sites):
///
/// - while typing in the address field: the top suggestion's site, or the site typed so far
///   when it already is an address, else the search engine (Return searches);
/// - a tab's first URL when its web view is created (the request only leaves once WebKit
///   has started the tab's web content process; the connection starts meanwhile).
///
/// The networking process preconnects in the page's own session (`-[WKWebView
/// _preconnectToServer:]`, WebKit SPI, present in iOS WebKit: KiteTests/PerfSPITests): the
/// selected tab's web view, or on a new tab the spare web view. Without either nothing is
/// sent. Each origin at most once per 30 s; never in private tabs (no traces in the shared
/// session), never in Low Power Mode.
@MainActor
enum Preconnect {
    private static var recent: [String: Date] = [:]
    private static let interval: TimeInterval = 30
    private static let selector = NSSelectorFromString("_preconnectToServer:")
    /// Preconnects sent (tests, bench).
    private(set) static var count = 0

    static func install() {
        // After every part's install(): the data layer replaces `DataSources.suggestions`.
        DispatchQueue.main.async { wrapSuggestions() }
    }

    /// Suggestions pass through: the first one that names a site is warmed.
    private static func wrapSuggestions() {
        let inner = DataSources.suggestions
        DataSources.suggestions = { text, store, completion in
            hintTyped(text, in: store)
            inner(text, store) { results in
                if let top = results.first(where: { $0.url != nil && $0.kind != .openTab }), let url = top.url {
                    hint(url, in: store)
                }
                completion(results)
            }
        }
    }

    /// What is typed so far: an address → its site; anything else → the search engine.
    static func hintTyped(_ text: String, in store: TabStore) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return }
        if let url = AddressInput.directURL(trimmed) { hint(url, in: store) }
        else { hint(Preferences.shared.searchEngine.searchURL(for: "kite"), in: store) }
    }

    /// The address field of `store`'s window will probably load `url`.
    static func hint(_ url: URL?, in store: TabStore) {
        guard !store.isPrivate else { return }
        hint(url, webView: store.selected?.webView ?? WebEngine.shared.spareWebViewForHints(isPrivate: false))
    }

    /// Preconnects to `url`'s origin in `webView`'s session.
    static func hint(_ url: URL?, webView: WKWebView?) {
        guard let url, let webView, webView.responds(to: selector), !ProcessInfo.processInfo.isLowPowerModeEnabled, !Bench.off("Preconnect"),
              !((webView as? KiteWebView)?.tab?.isPrivate ?? false),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty,
              let origin = URL(string: "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")) else { return }
        let now = Date()
        let key = origin.absoluteString
        if let last = recent[key], now.timeIntervalSince(last) < interval { return }
        if recent.count > 256 { recent = recent.filter { now.timeIntervalSince($0.value) < interval } }
        recent[key] = now
        webView.perform(selector, with: origin)
        count += 1
    }

    static func resetForTesting() { recent.removeAll(); count = 0 }
}
