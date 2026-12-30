import AppKit
import Punycode

/// One row in the omnibox dropdown (Brave) or the command bar (Arc).
@MainActor
struct Suggestion {
    enum Kind { case url, search, history, openTab, command }
    let kind: Kind
    let title: String
    let subtitle: String
    let url: URL?
    /// For `.openTab`: switch to this tab instead of loading.
    weak var tab: Tab?
    /// For `.command`.
    var action: (@MainActor () -> Void)?
    /// For `.history`: the visit count and last visit (search prediction's features).
    var visits = 0
    var lastVisit: Date?
    /// For `.history`: the row is a bookmark (`SuggestionRanking`).
    var isBookmark = false
    /// For `.history`: decayed picks of this page after the same typed prefix (0: none).
    var picks: Float = 0

    /// Whether a row shows the same words for both (its icon aside).
    func showsSameText(as other: Suggestion) -> Bool {
        kind == other.kind && title == other.title && subtitle == other.subtitle && url == other.url
    }
}

/// Turns typed text into a URL the way browsers do.
@MainActor
enum URLFixup {
    static func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let keyword = SearchKeywords.match(text) { return keyword.url }   // ":g cats" (Features)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if let source = DevTools.resolveTyped(text) { return source }       // view-source:…
        if let page = InternalPages.resolve(text) { return page }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://")
            || lower.hasPrefix("about:") || lower.hasPrefix("data:") {
            return URL(string: text)
        }
        if lower.hasPrefix("localhost") || lower.range(of: #"^\d{1,3}(\.\d{1,3}){3}(:\d+)?(/.*)?$"#, options: .regularExpression) != nil {
            return URL(string: "http://" + text)
        }
        // host.tld[/path] where tld is letters.
        if text.range(of: #"^[^/\s]+\.[a-zA-Z]{2,}(:\d+)?([/?#].*)?$"#, options: .regularExpression) != nil {
            return URL(string: "https://" + text)
        }
        return nil
    }

    static func navigationURL(for input: String) -> URL {
        url(from: input) ?? Preferences.shared.searchEngine.searchURL(input.trimmingCharacters(in: .whitespaces))
    }
}

/// Gathers suggestions from open tabs, history and the search engine. Results
/// arrive in stages (local first, then network) via the callback; a newer query
/// cancels an older one.
@MainActor
final class SuggestionEngine {
    private var generation = 0
    private var task: URLSessionDataTask?
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        return URLSession(configuration: configuration)
    }()

    /// Stop both the network task and pending history callbacks when the user
    /// leaves the field or starts navigating the visible results.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    /// `includeTabs`: Arc's command bar also offers "Switch to Tab".
    func query(_ text: String, model: BrowserModel?, includeTabs: Bool,
               update: @escaping @MainActor ([Suggestion]) -> Void) {
        cancel()
        let current = generation
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { update([]); return }
        // Typing on a new tab page, or in a command bar that opens a new tab: have a web
        // content process ready for the page (WebEngine's spare web view).
        if let model, model.selectedTab?.webView == nil || Self.commandBarOpensTab(in: model) {
            WebEngine.shared.prepareSpareWebView(for: model)
        }

        let isPrivate = model?.isPrivate == true
        var head: [Suggestion] = []
        if let keyword = SearchKeywords.match(trimmed) {
            head.append(Suggestion(kind: .search, title: keyword.query, subtitle: "\(keyword.engine.name) Search", url: keyword.url))
            update(head)
            return
        }
        let typedURL = URLFixup.url(from: trimmed)
        if let url = typedURL {
            head.append(Suggestion(kind: .url, title: trimmed, subtitle: "Open", url: url))
        } else {
            let engine = Preferences.shared.searchEngine
            head.append(Suggestion(kind: .search, title: trimmed, subtitle: "\(engine.title) Search",
                                   url: engine.searchURL(trimmed)))
            if !isPrivate { Preconnect.hint(head.last?.url, in: model) }   // Enter will most likely search
        }
        var tabs: [Suggestion] = []
        if includeTabs, let model {
            let needle = trimmed.lowercased()
            let units = PlainText.typed(needle)
            func matches(_ text: String) -> Bool {
                // Use the same fast comparison as tab search. Keep Swift's character
                // comparisons for combining marks, emoji and other scripts.
                withUnsafeTemporaryAllocation(of: UInt16.self, capacity: text.utf8.count) { buffer in
                    guard let count = PlainText.write(text, to: buffer) else { return text.lowercased().contains(needle) }
                    return PlainText.contains(UnsafeBufferPointer(rebasing: buffer[..<count]), units)
                }
            }
            for tab in model.allTabs where matches(tab.title) || tab.url.map({ matches($0.absoluteString) }) == true {
                tabs.append(Suggestion(kind: .openTab, title: tab.displayTitle, subtitle: "Switch to Tab", url: tab.url, tab: tab))
                if tabs.count == 3 { break }
            }
        }
        var history: [Suggestion] = []
        var searches: [Suggestion] = []
        let publish = { update(head + tabs + history + searches) }
        publish()

        // Bookmarks and the pick statistics are matched and ranked with the history rows, on
        // the history queue; the main thread hands over two references.
        let ranking = SuggestionRanking(typed: trimmed, bookmarks: BookmarkSuggestions.current,
                                        stats: model.flatMap { SearchPredictor.pickStats(in: $0) })
        HistoryStore.shared.search(trimmed, limit: 5) { entries in
            let rows = ranking.rank(history: entries)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard current == self.generation else { return }
                    history = rows.map {
                        Suggestion(kind: .history, title: $0.title.isEmpty ? $0.url.host ?? "" : $0.title,
                                   subtitle: Self.display($0.url), url: $0.url, visits: $0.visits, lastVisit: $0.lastVisit,
                                   isBookmark: $0.bookmark, picks: $0.picks)
                    }
                    if !isPrivate { Preconnect.hint(history.first?.url, in: model) }   // the top hit, inline-completed
                    // Inline-complete the top history hit if it starts with what was typed.
                    publish()
                }
            }
        }

        // Never send keystrokes to a search engine from a Private window.
        guard !isPrivate, Preferences.shared.searchSuggestions, typedURL == nil,
              let suggestURL = Preferences.shared.searchEngine.suggestURL(trimmed) else { return }
        let engine = Preferences.shared.searchEngine
        task = Self.session.dataTask(with: suggestURL) { data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) else { return }
            var phrases: [String] = []
            if let array = json as? [Any], array.count > 1, let list = array[1] as? [Any] {
                phrases = list.compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["phrase"] as? String) }
            } else if let list = json as? [[String: Any]] {
                phrases = list.compactMap { $0["phrase"] as? String }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard current == self.generation else { return }
                    searches = phrases.filter { $0.lowercased() != trimmed.lowercased() }.prefix(4).map {
                        Suggestion(kind: .search, title: $0, subtitle: "", url: engine.searchURL($0))
                    }
                    publish()
                }
            }
        }
        task?.resume()
    }

    // MARK: Warm-up

    /// A bar opened (the omnibox took focus, the command bar showed). The bookmark index is
    /// made if the bookmarks changed, the search predictor's statistics load, and, where
    /// preloading is allowed (Performance, `Predict.allowed`, not a private or agent's window),
    /// the search connections are opened before the first keystroke
    /// (docs/research/engine-survey/preload.md, F2):
    /// - the search engine's origin is preconnected in the page's session (`Preconnect`, once per
    ///   origin per 30 s);
    /// - with search suggestions on, a HEAD request goes to the suggestion endpoint with an empty
    ///   query on the suggestions' own URLSession (another connection pool than WebKit's), at
    ///   most once per 30 s.
    /// Nothing typed is sent: both requests are made before anything is typed, with fixed URLs.
    static func barOpened(in model: BrowserModel?) {
        _ = BookmarkSuggestions.current
        guard let model, !model.isPrivate else { return }
        SearchPredictor.barOpened(in: model)
        guard Predict.allowed, SearchPredictor.mayPredict(in: model) else { return }
        // A paste followed by Return can leave no time to start WebKit on the first edit.
        if commandBarOpensTab(in: model) { WebEngine.shared.prepareSpareWebView(for: model) }
        let engine = Preferences.shared.searchEngine
        warmTransport.preconnect(engine.searchURL(""), model)
        guard Preferences.shared.searchSuggestions, let url = engine.suggestURL("") else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSuggestWarm) >= warmInterval else { return }
        lastSuggestWarm = now
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        request.httpMethod = "HEAD"
        warmTransport.head(request)
    }

    static let warmInterval: TimeInterval = 30
    private static var lastSuggestWarm = Date.distantPast

    /// How the warm-up reaches the network (self-tests replace it).
    struct WarmTransport {
        var preconnect: @MainActor (URL, BrowserModel) -> Void
        var head: @MainActor (URLRequest) -> Void
    }
    static var warmTransport = WarmTransport(
        preconnect: { url, model in Preconnect.hint(url, in: model) },
        head: { request in SuggestionEngine.session.dataTask(with: request).resume() })

    #if DEBUG
    static func resetWarmUpForTesting() { lastSuggestWarm = .distantPast }
    #endif

    private static func commandBarOpensTab(in model: BrowserModel) -> Bool {
        guard let controller = (NSApp.delegate as? AppDelegate)?.windows.first(where: { $0.model === model }),
              let bar = controller.commandBar else { return false }
        return bar.mode != .currentTab
    }

    /// URL shown without scheme and "www.", like Brave and Arc do. User name and
    /// password are never shown (`https://bank.com@evil.com` reads `evil.com`).
    static func display(_ url: URL) -> String { URLDisplay.parts(url).text }
}

/// How the chrome writes URLs (omnibox, suggestions, site info, hover cards).
@MainActor
enum URLDisplay {
    /// `text`: the URL without scheme, credentials and "www."; it starts with the
    /// host (and port), `hostLength` UTF-16 units long: the part to emphasize.
    /// Other schemes keep their scheme (credentials still dropped), no emphasis.
    static func parts(_ url: URL) -> (text: String, hostLength: Int) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return (url.absoluteString, 0)
        }
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
        }
        let scheme = components.scheme?.lowercased()
        guard scheme == "http" || scheme == "https", let rawHost = components.percentEncodedHost, !rawHost.isEmpty else {
            return (components.string ?? url.absoluteString, 0)
        }
        var host = displayHost(rawHost)
        if host.hasPrefix("www."), host.dropFirst(4).contains(".") { host.removeFirst(4) }
        if let port = components.port { host += ":\(port)" }
        var text = host + components.percentEncodedPath
        if let query = components.percentEncodedQuery { text += "?" + query }
        if let fragment = components.percentEncodedFragment { text += "#" + fragment }
        if text.hasSuffix("/") { text.removeLast() }
        return (text, min((host as NSString).length, (text as NSString).length))
    }

    /// Full URL for editing: credentials dropped (Chrome never shows them).
    static func editString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user != nil || components.password != nil else { return url.absoluteString }
        components.user = nil
        components.password = nil
        return components.string ?? url.absoluteString
    }

    /// The host as people read it: IDN labels decoded to Unicode, except labels
    /// that could imitate another name, which stay punycode: Latin mixed with
    /// Cyrillic or Greek in one label, or a label of only Latin-lookalike
    /// Cyrillic/Greek letters under a Latin TLD ("аррӏе.com").
    static func displayHost(_ host: String) -> String {
        let lower = host.lowercased()
        guard lower.contains("xn--") else { return lower }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.contains(where: { $0.hasPrefix("xn--") }) else { return lower }
        let decoded = labels.map { label -> String in
            guard label.hasPrefix("xn--"), let unicode = label.dropFirst(4).punycodeDecoded, !unicode.isEmpty else { return label }
            return unicode
        }
        let tldIsLatin = decoded.last.map { scripts(of: $0) == [.latin] } ?? false
        var result: [String] = []
        for (label, original) in zip(decoded, labels) {
            guard label != original else { result.append(label); continue }
            let found = scripts(of: label)
            let mixes = found.count > 1
            let hasUnsafeScalar = label.unicodeScalars.contains { scalar in
                switch scalar.properties.generalCategory {
                case .format, .control, .nonspacingMark, .enclosingMark: return true
                default: return spoofDelimiters.contains(scalar)
                }
            }
            let lookalike = tldIsLatin && !found.contains(.latin) && !found.isEmpty
                && label.unicodeScalars.allSatisfy { !$0.properties.isAlphabetic || confusables.contains($0) }
            result.append(mixes || hasUnsafeScalar || lookalike ? original : label)
        }
        return result.joined(separator: ".")
    }

    /// URL-delimiter lookalikes (fraction slash, fullwidth dot/at/slash) that must stay punycode.
    private static let spoofDelimiters = Set("⁄∕／。．＠".unicodeScalars)

    enum Script: Hashable { case latin, cyrillic, greek, other }

    static func scripts(of label: String) -> Set<Script> {
        var found = Set<Script>()
        for scalar in label.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: found.insert(.latin)
            case 0x400...0x52F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F: found.insert(.cyrillic)
            case 0x370...0x3FF, 0x1F00...0x1FFF: found.insert(.greek)
            default: found.insert(.other)
            }
        }
        return found
    }

    /// Cyrillic and Greek letters that look like Latin ones.
    private static let confusables = Set("аеорсухіјѕԁԛԝүһӏкмнтвɡοαρνικτυχεηзъь".unicodeScalars)

    /// `host` shortened from the left ("…mail.example.co.uk") so that it fits in
    /// `width` with its registrable domain still visible: a long subdomain can't
    /// push the real site out of view.
    static func elideHost(_ host: String, font: NSFont, width: CGFloat) -> String {
        func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: [.font: font]).width <= width }
        guard width > 0, !fits(host) else { return host }
        let (bare, port): (String, String) = {
            if let colon = host.lastIndex(of: ":"),
               host.lastIndex(of: "]").map({ colon > $0 }) ?? !host.contains("]") {
                return (String(host[..<colon]), String(host[colon...]))
            }
            return (host, "")
        }()
        let siteLabels = max(1, SiteOrigin.registrable(bare).split(separator: ".").count)
        var labels = bare.split(separator: ".").map(String.init)
        while labels.count > siteLabels {
            labels.removeFirst()
            let candidate = "\u{2026}" + labels.joined(separator: ".") + port
            if fits(candidate) { return candidate }
        }
        // Even the site doesn't fit: keep its end (the TLD side names the site).
        var tail = labels.joined(separator: ".") + port
        while tail.count > 1, !fits("\u{2026}" + tail) { tail.removeFirst() }
        return "\u{2026}" + tail
    }

    /// The host part of `url` for a one-line label, elided from the left to fit.
    static func elidedHost(of url: URL, font: NSFont, width: CGFloat) -> String {
        let (text, hostLength) = parts(url)
        let host = hostLength > 0 ? (text as NSString).substring(to: hostLength) : text
        return elideHost(host, font: font, width: width)
    }
}
