import Foundation

extension Notification.Name {
    static let preferencesDidChange = Notification.Name("KitePreferencesDidChange")
}

/// User settings, in `UserDefaults`. Every setting is a property here (feature code may
/// add more in an extension next to the feature, with the same pattern). Changes post
/// `.preferencesDidChange`.
@MainActor
final class Preferences {
    static let shared = Preferences()
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.adBlocking: true,
            Key.blockCookieBanners: true,
            Key.blockPopups: true,
            Key.searchEngine: SearchEngine.google.rawValue,
            Key.searchSuggestions: true,
            Key.addressBarAtBottom: true,
            Key.restoreTabs: true,
            Key.tabSleepMinutes: 180,
            Key.showFullURL: false,
            Key.requestDesktopOnIPad: true,
            // Off as in Safari and on the Mac, in every build.
            Key.webInspector: false,
        ])
    }

    enum Key {
        static let adBlocking = "adBlocking"
        static let blockCookieBanners = "blockCookieBanners"
        static let blockPopups = "blockPopups"
        static let searchEngine = "searchEngine"
        static let searchSuggestions = "searchSuggestions"
        static let addressBarAtBottom = "addressBarAtBottom"
        static let restoreTabs = "restoreTabs"
        static let tabSleepMinutes = "tabSleepMinutes"
        static let showFullURL = "showFullURL"
        static let requestDesktopOnIPad = "requestDesktopOnIPad"
        static let webInspector = "webInspector"
    }

    func bool(_ key: String) -> Bool { defaults.bool(forKey: key) }
    func set(_ value: Any?, for key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: .preferencesDidChange, object: self, userInfo: ["key": key])
    }

    var adBlocking: Bool { get { bool(Key.adBlocking) } set { set(newValue, for: Key.adBlocking) } }
    var blockCookieBanners: Bool { get { bool(Key.blockCookieBanners) } set { set(newValue, for: Key.blockCookieBanners) } }
    var blockPopups: Bool { get { bool(Key.blockPopups) } set { set(newValue, for: Key.blockPopups) } }
    var searchSuggestions: Bool { get { bool(Key.searchSuggestions) } set { set(newValue, for: Key.searchSuggestions) } }
    /// iPhone: Safari's "Tab Bar" (bottom) vs "Single Tab" (top) layout.
    var addressBarAtBottom: Bool { get { bool(Key.addressBarAtBottom) } set { set(newValue, for: Key.addressBarAtBottom) } }
    var restoreTabs: Bool { get { bool(Key.restoreTabs) } set { set(newValue, for: Key.restoreTabs) } }
    var showFullURL: Bool { get { bool(Key.showFullURL) } set { set(newValue, for: Key.showFullURL) } }
    var requestDesktopOnIPad: Bool { get { bool(Key.requestDesktopOnIPad) } set { set(newValue, for: Key.requestDesktopOnIPad) } }
    /// Pages can be inspected from Safari on a connected Mac (`WKWebView.isInspectable`).
    var webInspector: Bool { get { bool(Key.webInspector) } set { set(newValue, for: Key.webInspector) } }
    /// Background tabs unused this long drop their web view (0: never).
    var tabSleepMinutes: Int { get { defaults.integer(forKey: Key.tabSleepMinutes) } set { set(newValue, for: Key.tabSleepMinutes) } }

    var searchEngine: SearchEngine {
        get { SearchEngine(rawValue: defaults.string(forKey: Key.searchEngine) ?? "") ?? .google }
        set { set(newValue.rawValue, for: Key.searchEngine) }
    }
}

enum SearchEngine: String, CaseIterable {
    case google, duckDuckGo, bing, brave, kagi, ecosia, startpage

    var name: String {
        switch self {
        case .google: "Google"
        case .duckDuckGo: "DuckDuckGo"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .kagi: "Kagi"
        case .ecosia: "Ecosia"
        case .startpage: "Startpage"
        }
    }

    func searchURL(for query: String) -> URL {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? query
        let base = switch self {
        case .google: "https://www.google.com/search?q="
        case .duckDuckGo: "https://duckduckgo.com/?q="
        case .bing: "https://www.bing.com/search?q="
        case .brave: "https://search.brave.com/search?q="
        case .kagi: "https://kagi.com/search?q="
        case .ecosia: "https://www.ecosia.org/search?q="
        case .startpage: "https://www.startpage.com/do/search?q="
        }
        return URL(string: base + q)!
    }

    /// Suggestion endpoint (OpenSearch JSON: `[query, [suggestions]]`).
    func suggestURL(for query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? query
        let base: String? = switch self {
        case .google: "https://suggestqueries.google.com/complete/search?client=firefox&q="
        case .duckDuckGo: "https://duckduckgo.com/ac/?type=list&q="
        case .bing: "https://api.bing.com/osjson.aspx?query="
        case .brave: "https://search.brave.com/api/suggest?q="
        case .kagi: "https://kagi.com/api/autosuggest?q="
        case .ecosia: "https://ac.ecosia.org/autocomplete?type=list&q="
        case .startpage: nil
        }
        return base.flatMap { URL(string: $0 + q) }
    }
}
