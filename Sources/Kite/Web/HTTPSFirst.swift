import Foundation
import WebKit

/// HTTPS-First (Settings ▸ Privacy, on by default): an `http://` page (a link, a redirect, a
/// bookmark, history) is loaded over HTTPS when the site supports it, and over http when not.
/// WebKit's own `preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP` (macOS 15.2+, iOS 18.2+,
/// main frame only), plus three things WebKit doesn't do (measured in docs/privacy-protections.md):
///
/// - **Exceptions**: IP addresses, `localhost`, single-label names (`router`, `nas`), local and
///   reserved suffixes (`.local`, `.lan`, `.internal`, `.home.arpa`, …) and explicit ports other
///   than 80. A router or a dev server almost never has a certificate, and WebKit keeps the port
///   when it upgrades (`http://host:8080` → `https://host:8080`).
/// - **Session memory**: WebKit tries again on every load. A host whose upgraded load ended on
///   http is remembered until Kite quits (normal and private windows separately, memory only),
///   and later loads go straight to http with no attempt.
/// - **A bound**: a host whose port 443 drops packets makes WebKit wait ~3.9 s before it falls
///   back. Kite falls back itself after 1.5 s when the server hasn't started a TLS handshake
///   (no server-trust challenge, no response) by then. A server that answers TLS, even slowly,
///   is left to WebKit.
///
/// Typed addresses are not affected: `example.com` in the address bar already becomes
/// `https://example.com` (`URLFixup`), with no http fallback, so an attacker can't turn a typed
/// address into http (iOS: `AddressInput`, the same rule).
///
/// The iOS app compiles this file unchanged (iOS/project.yml; its `Preferences.httpsFirst` is in
/// iOS/Kite/Features/Privacy/NavigationProtections.swift, its call sites in iOS's TabWebDelegate).
@MainActor
enum HTTPSFirst {
    static var isEnabled: Bool { Preferences.shared.httpsFirst }

    /// How long an upgraded load may go without a sign of TLS from the server before Kite falls back.
    static var bound: TimeInterval = 1.5

    /// Hosts whose upgraded load fell back to http this session; [private windows, normal windows].
    private static var fellBack: [Bool: Set<String>] = [:]
    /// Hosts that answered TLS this session (a resumed TLS session may skip the challenge): no bound for them.
    private static var answeredTLS: [Bool: Set<String>] = [:]

    static func forgetPrivate() {
        fellBack[true] = nil
        answeredTLS[true] = nil
    }

    static func didFallBack(_ host: String, isPrivate: Bool) -> Bool { fellBack[isPrivate]?.contains(host) ?? false }

    /// A server-trust challenge in any tab, for any load (TabWebDelegate): `host` speaks TLS. An upgraded
    /// load to it later may reuse that connection and then gets no challenge of its own: without this,
    /// a slow server (no response within the bound) would be taken for one without HTTPS and fall back.
    static func noteTLS(host: String, isPrivate: Bool) { answeredTLS[isPrivate, default: []].insert(host.lowercased()) }
    static func hasAnsweredTLS(_ host: String, isPrivate: Bool) -> Bool { answeredTLS[isPrivate]?.contains(host.lowercased()) ?? false }

    #if DEBUG
    /// Self-test: lets an explicit port through (a loopback server can't listen on 80).
    static var allowsAnyPortForTesting = false
    static func resetForTesting() { fellBack = [:]; answeredTLS = [:] }
    #endif

    /// Whether `url` gets HTTPS-First at all (the setting aside).
    static func isCandidate(_ url: URL, isPrivate: Bool) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if let port = url.port, port != 80 {
            #if DEBUG
            if !allowsAnyPortForTesting { return false }
            #else
            return false
            #endif
        }
        return !isExempt(host: host) && !didFallBack(host, isPrivate: isPrivate)
    }

    private static let localSuffixes = [".local", ".localhost", ".lan", ".home", ".internal", ".intranet", ".corp",
                                        ".localdomain", ".home.arpa", ".test", ".example", ".invalid"]

    /// Hosts that are never upgraded: IP addresses, `localhost`, single-label and local names.
    static func isExempt(host raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || !host.contains(".") || host.contains(":") { return true }   // ":": IPv6
        if host.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) { return true }   // IPv4
        return localSuffixes.contains { host.hasSuffix($0) }
    }

    /// One tab's upgraded load in flight (TabWebDelegate keeps one).
    @MainActor
    final class Tracker {
        private var url: URL?
        private var host: String?
        private var isPrivate = false
        private var timer: DispatchWorkItem?
        private weak var webView: WKWebView?

        /// `decidePolicyFor navigationAction`, main frame: sets WebKit's policy for an http page.
        func prepare(_ preferences: WKWebpagePreferences, for action: WKNavigationAction, in webView: WKWebView, isPrivate: Bool) {
            guard action.targetFrame?.isMainFrame == true, let url = action.request.url else { return }
            if url == self.url, timer != nil || host != nil {
                // WebKit's own fallback asks again for the same URL: leave the bound and the policy as they are.
                if #available(macOS 15.2, iOS 18.2, *) { preferences.preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP }
                return
            }
            clear()
            guard HTTPSFirst.isEnabled, HTTPSFirst.isCandidate(url, isPrivate: isPrivate) else { return }
            guard #available(macOS 15.2, iOS 18.2, *) else { return }
            preferences.preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP
            let host = url.host!.lowercased()
            self.url = url
            self.host = host
            self.isPrivate = isPrivate
            self.webView = webView
            // The bound: plain GET loads only (Kite loads the http URL again itself), not back/forward
            // (that would add a history entry), not for a host that already answered TLS.
            guard (action.request.httpMethod ?? "GET").uppercased() == "GET", action.request.httpBody == nil,
                  action.navigationType != .backForward,
                  !(HTTPSFirst.answeredTLS[isPrivate]?.contains(host) ?? false) else { return }
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.boundExpired() } }
            timer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + HTTPSFirst.bound, execute: work)
        }

        /// A server-trust challenge: the server started a TLS handshake (`noteTLS` records the host).
        func tlsAnswered(host challenged: String) {
            guard challenged.lowercased() == host else { return }
            timer?.cancel(); timer = nil
        }

        /// The main frame's response arrived (http or https).
        func responded() { timer?.cancel(); timer = nil }

        /// `didCommit`: an upgraded load that ended on http fell back.
        func committed(_ url: URL?) {
            defer { clear() }
            guard let host, let url, url.host?.lowercased() == host else { return }
            if url.scheme?.lowercased() == "http" { HTTPSFirst.fellBack[isPrivate, default: []].insert(host) }
            else if url.scheme?.lowercased() == "https" { HTTPSFirst.answeredTLS[isPrivate, default: []].insert(host) }
        }

        /// The load failed or stopped (not when a newer load replaced it: that one is in flight now).
        func ended(in webView: WKWebView) { if !webView.isLoading { clear() } }

        private func clear() {
            timer?.cancel(); timer = nil
            url = nil; host = nil; webView = nil
        }

        private func boundExpired() {
            timer = nil
            guard let url, let host, let webView, webView.isLoading else { clear(); return }
            HTTPSFirst.fellBack[isPrivate, default: []].insert(host)
            clear()
            webView.load(URLRequest(url: url))   // the host is now on the session list: plain http
        }
    }
}
