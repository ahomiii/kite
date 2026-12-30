import Foundation

// The Mac types the shared predictor files (Sources/Kite/Predict: SearchPredictor*,
// NewTabPredictor) name, given to iOS under the same names so those files compile
// unchanged: one typing net, one feature schema and one file format on both platforms.

/// A window's tabs: the Mac's `BrowserModel` is the iOS `TabStore`.
typealias BrowserModel = TabStore

extension TabStore {
    var selectedTab: Tab? { selected }
    /// No agents drive tabs on iOS.
    func isAgentTab(_ tab: Tab) -> Bool { false }
}

extension Tab {
    /// No agents drive tabs on iOS.
    var agentClient: AnyObject? { nil }
}

/// The Mac's headless agent runs: none on iOS.
@MainActor
enum AgentHeadless {
    static let isHidden = false
    static func isAgentModel(_ model: BrowserModel) -> Bool { false }
}

/// The Mac's navigation journal and next-site net (Net D) are not on iOS: the shared
/// predictors' calls into them do nothing, and the new tab page uses its time-of-day counts.
@MainActor
final class NavJournal {
    enum Source { case typed }
    static let enabled = false
    static let shared = NavJournal()
    static func mayRecord(tab: Tab, in model: BrowserModel) -> Bool { false }
    func expect(_ source: Source, tabID: UUID) {}
}

@MainActor
final class NextSiteNet {
    static let shared = NextSiteNet()
    func newTabGuess(_ completion: @escaping @MainActor (URL?, Float) -> Void) { completion(nil, 0) }
}

/// The Mac's address bar row (Sources/Kite/Model/Suggestions.swift), which the shared
/// predictor reads. `AddressBarPrediction` maps the iOS suggestions to these.
struct PredictRow {
    enum Kind { case url, search, history, openTab, command }
    var kind: Kind
    var title: String
    var url: URL?
    var visits = 0
    var lastVisit: Date?
}

// Inside the shared predictor, `Suggestion` is the Mac's row, not the iOS `Suggestion`.
extension SearchPredictor { typealias Suggestion = PredictRow }
extension SearchFeatures { typealias Suggestion = PredictRow }

/// The Mac's typed-text reading: a URL as the address field would open it, nil for a search.
@MainActor
enum URLFixup {
    static func url(from input: String) -> URL? {
        AddressInput.directURL(input.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The Mac's way of writing a URL as text (`URLDisplay.parts`): without scheme, credentials
/// and "www.", host lowercased, the trailing "/" dropped. Features 1, 3, 5 and 23 read it,
/// so it must be the Mac's to the character. (Punycode hosts stay encoded here; the Mac shows
/// them decoded when safe: such hosts read differently in those features.)
enum URLDisplay {
    static func parts(_ url: URL) -> (text: String, hostLength: Int) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return (url.absoluteString, 0) }
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
        }
        let scheme = components.scheme?.lowercased()
        guard scheme == "http" || scheme == "https", let rawHost = components.percentEncodedHost, !rawHost.isEmpty else {
            return (components.string ?? url.absoluteString, 0)
        }
        var host = rawHost.lowercased()
        if host.hasPrefix("www."), host.dropFirst(4).contains(".") { host.removeFirst(4) }
        if let port = components.port { host += ":\(port)" }
        var text = host + components.percentEncodedPath
        if let query = components.percentEncodedQuery { text += "?" + query }
        if let fragment = components.percentEncodedFragment { text += "#" + fragment }
        if text.hasSuffix("/") { text.removeLast() }
        return (text, min((host as NSString).length, (text as NSString).length))
    }
}
