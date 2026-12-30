import WebKit

extension WKWebView {
    /// The cookies the tab's engine holds, for Kite's own requests on the page's behalf (the video downloader,
    /// yt-dlp): WebKit's data store, or a Chromium tab's profile read through DevTools.
    @MainActor
    func kiteAllCookies() async -> [HTTPCookie] {
        if let chromium = self as? ChromiumWebView { return await chromium.profileCookies() }
        return await configuration.websiteDataStore.httpCookieStore.allCookies()
    }
}

extension ChromiumWebView {
    /// Every cookie of the tab's profile (`Network.getAllCookies`; an engine without it: `Storage.getCookies`, then
    /// the cookies for the page and its frames, `Network.getCookies`).
    func profileCookies(for urls: [URL] = []) async -> [HTTPCookie] {
        var raw: [[String: Any]]?
        if urls.isEmpty {
            for method in ["Network.getAllCookies", "Storage.getCookies"] {
                if let list = (try? await devTools(method, [:], timeout: 10))?["cookies"] as? [[String: Any]] { raw = list; break }
            }
        }
        if raw == nil {
            var params: [String: Any] = [:]
            if !urls.isEmpty { params["urls"] = urls.map(\.absoluteString) }
            raw = (try? await devTools("Network.getCookies", params, timeout: 10))?["cookies"] as? [[String: Any]]
        }
        return (raw ?? []).compactMap(Self.cookie(fromDevTools:))
    }

    /// The engine's User-Agent as pages see it (`navigator.userAgent`, read once per launch).
    func engineUserAgent() async -> String? {
        if let custom = customUserAgent, !custom.isEmpty { return custom }
        if let known = Self.knownUserAgent { return known }
        let agent = (try? await evaluatePage(expression: "navigator.userAgent", awaitPromise: false)) as? String
        if let agent, !agent.isEmpty { Self.knownUserAgent = agent }
        return agent
    }

    private static var knownUserAgent: String?

    /// A DevTools `Network.Cookie` as an HTTPCookie.
    nonisolated static func cookie(fromDevTools entry: [String: Any]) -> HTTPCookie? {
        guard let name = entry["name"] as? String, let value = entry["value"] as? String,
              let domain = entry["domain"] as? String else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: entry["path"] as? String ?? "/",
        ]
        if entry["secure"] as? Bool == true { properties[.secure] = "TRUE" }
        if entry["session"] as? Bool != true, let expires = (entry["expires"] as? NSNumber)?.doubleValue, expires > 0 {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        } else {
            properties[.discard] = "TRUE"
        }
        if let sameSite = entry["sameSite"] as? String {
            properties[.sameSitePolicy] = sameSite.lowercased() == "strict" ? HTTPCookieStringPolicy.sameSiteStrict.rawValue
                : sameSite.lowercased() == "lax" ? HTTPCookieStringPolicy.sameSiteLax.rawValue : nil
        }
        if entry["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        return HTTPCookie(properties: properties)
    }
}
