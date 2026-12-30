import Foundation

/// Turns what was typed in the address field into a URL: a search keyword (":g cats",
/// `SearchKeywords`, shared with the Mac), a URL as typed, a host ("apple.com",
/// "localhost:8080", an IP) with https:// added, or a search.
enum AddressInput {
    static func url(for input: String, engine: SearchEngine? = nil) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let keyword = SearchKeywords.match(text) { return keyword.url }
        if let url = directURL(text) { return url }
        let engine = engine ?? MainActor.assumeIsolated { Preferences.shared.searchEngine }
        return engine.searchURL(for: text)
    }

    /// The URL `text` names, or nil if it reads as a search.
    static func directURL(_ text: String) -> URL? {
        if text.contains(" ") { return nil }
        let lower = text.lowercased()
        for scheme in ["http://", "https://", "about:", "file://", "data:", "blob:", "mailto:", "tel:"] where lower.hasPrefix(scheme) {
            return URL(string: text)
        }
        if lower.hasPrefix("localhost") || isIPAddress(hostPart(lower)) {
            return URL(string: "http://" + text)
        }
        let host = hostPart(lower)
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."),
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
        let tld = host.split(separator: ".").last.map(String.init) ?? ""
        guard tld.count >= 2, tld.allSatisfy(\.isLetter) || tld.hasPrefix("xn--") else { return nil }
        return URL(string: "https://" + text)
    }

    private static func hostPart(_ text: String) -> String {
        var host = Substring(text)
        if let end = host.firstIndex(where: { "/?#".contains($0) }) { host = host[..<end] }
        if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber) { host = host[..<colon] }
        return String(host)
    }

    private static func isIPAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}

extension CharacterSet {
    /// A query value's characters (SearchKeywords, as on the Mac): no &, +, =, ?, #.
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?#")
        return set
    }()
}
