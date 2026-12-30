import Foundation

/// Brave's search shortcuts in the address bar: ":g cats" searches Google,
/// ":w Ada Lovelace" Wikipedia, and so on.
enum SearchKeywords {
    struct Engine {
        let keyword: String
        let name: String
        let template: String   // "%s" = query
    }

    static let engines: [Engine] = [
        Engine(keyword: "g", name: "Google", template: "https://www.google.com/search?q=%s"),
        Engine(keyword: "br", name: "Brave Search", template: "https://search.brave.com/search?q=%s"),
        Engine(keyword: "b", name: "Bing", template: "https://www.bing.com/search?q=%s"),
        Engine(keyword: "d", name: "DuckDuckGo", template: "https://duckduckgo.com/?q=%s"),
        Engine(keyword: "k", name: "Kagi", template: "https://kagi.com/search?q=%s"),
        Engine(keyword: "sp", name: "Startpage", template: "https://www.startpage.com/do/search?q=%s"),
        Engine(keyword: "e", name: "Ecosia", template: "https://www.ecosia.org/search?q=%s"),
        Engine(keyword: "q", name: "Qwant", template: "https://www.qwant.com/?q=%s"),
        Engine(keyword: "w", name: "Wikipedia", template: "https://en.wikipedia.org/wiki/Special:Search?search=%s"),
        Engine(keyword: "y", name: "YouTube", template: "https://www.youtube.com/results?search_query=%s"),
        Engine(keyword: "yt", name: "YouTube", template: "https://www.youtube.com/results?search_query=%s"),
        Engine(keyword: "gh", name: "GitHub", template: "https://github.com/search?q=%s"),
        Engine(keyword: "m", name: "Maps", template: "https://www.google.com/maps/search/%s"),
        Engine(keyword: "a", name: "Amazon", template: "https://www.amazon.com/s?k=%s"),
    ]

    struct Match {
        let engine: Engine
        let query: String
        let url: URL
    }

    /// ":g cats" → Google search for "cats". nil when the text isn't a keyword search.
    static func match(_ input: String) -> Match? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(":"), let space = text.firstIndex(of: " ") else { return nil }
        let keyword = text[text.index(after: text.startIndex)..<space].lowercased()
        let query = text[space...].trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let engine = engines.first(where: { $0.keyword == keyword }) else { return nil }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? query
        guard let url = URL(string: engine.template.replacingOccurrences(of: "%s", with: encoded)) else { return nil }
        return Match(engine: engine, query: query, url: url)
    }
}
