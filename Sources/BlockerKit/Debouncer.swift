import Foundation

/// Debouncing (Brave's "debounce", 48 rules in its Local Data component): a link to a known
/// tracking redirector (`go.redirectingat.com/?url=…`, `click.linksynergy.com/deeplink?murl=…`,
/// e-mail click trackers, `googleadservices.com/pagead/aclk?adurl=…`) goes straight to the
/// destination the redirector would have sent the browser to, so the tracker never sees the
/// visit. Rules: `Resources/Blocker/debounce.json`, Brave's format (MPL-2.0, `brave/adblock-lists`
/// `brave-lists/debounce.json`): `include` / `exclude` URL patterns (`*://*.host/path*`),
/// `action` `redirect` (the destination is a query parameter), `base64,redirect` (the same,
/// base64), `regex-path` (capture groups of a regex on the path) or `regex-path-template`,
/// `param`, optional `prepend_scheme`. Rules behind a Brave preference (de-AMP) are skipped.
///
/// As in Brave, a destination must be an http(s) URL on another site than the redirector, and
/// the app applies it to main-frame GET navigations only (`destination(for:)`).
public struct Debouncer: Sendable {
    struct Rule: Sendable {
        var include: [Pattern]
        var exclude: [Pattern]
        var action: String
        var parameter: String
        var prependScheme: String?
        var template: String?
    }

    /// A Chromium URL match pattern: `*://*.example.com/path*` (scheme `*` = http and https,
    /// host `*.x` = x and its subdomains, `*` in the path-and-query matches anything).
    struct Pattern: Sendable {
        var scheme: String
        var host: String
        var subdomains: Bool
        var path: [Substring]   // split at `*`

        init?(_ text: String) {
            guard let schemeEnd = text.range(of: "://") else { return nil }
            scheme = String(text[..<schemeEnd.lowerBound]).lowercased()
            let rest = text[schemeEnd.upperBound...]
            let slash = rest.firstIndex(of: "/") ?? rest.endIndex
            var hostPart = String(rest[..<slash]).lowercased()
            subdomains = hostPart.hasPrefix("*.") || hostPart == "*"
            if hostPart.hasPrefix("*.") { hostPart.removeFirst(2) }
            if hostPart == "*" { hostPart = "" }
            host = hostPart
            let pathPart = rest[slash...]
            path = (pathPart.isEmpty ? "/*" : pathPart).split(separator: "*", omittingEmptySubsequences: false)
            guard scheme == "*" || scheme == "http" || scheme == "https" else { return nil }
        }

        func matches(_ url: URL) -> Bool {
            guard let urlScheme = url.scheme?.lowercased(), urlScheme == "http" || urlScheme == "https",
                  scheme == "*" || scheme == urlScheme, let urlHost = url.host?.lowercased() else { return false }
            if !host.isEmpty {
                guard urlHost == host || (subdomains && urlHost.hasSuffix("." + host)) else { return false }
            }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let urlPath = components?.percentEncodedPath ?? ""
            var target = urlPath.isEmpty ? "/" : urlPath
            if let query = components?.percentEncodedQuery { target += "?" + query }
            return Self.glob(path, Substring(target))
        }

        /// `parts` (the pattern split at `*`) match the whole of `text`.
        static func glob(_ parts: [Substring], _ text: Substring) -> Bool {
            guard let first = parts.first else { return text.isEmpty }
            guard text.hasPrefix(first) else { return false }
            var rest = text.dropFirst(first.count)
            if parts.count == 1 { return rest.isEmpty }
            for (index, part) in parts.enumerated().dropFirst() {
                if index == parts.count - 1 { return part.isEmpty || rest.hasSuffix(part) }
                guard !part.isEmpty else { continue }
                guard let found = rest.range(of: part) else { return false }
                rest = rest[found.upperBound...]
            }
            return true
        }
    }

    let rules: [Rule]

    public var ruleCount: Int { rules.count }

    /// Rules from Brave's debounce JSON (`data`); unknown actions and preference-gated rules are left out.
    public init(json data: Data) {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        rules = entries.compactMap { entry in
            guard entry["pref"] == nil, let action = entry["action"] as? String,
                  ["redirect", "base64,redirect", "regex-path", "regex-path-template"].contains(action),
                  let parameter = entry["param"] as? String, !parameter.isEmpty else { return nil }
            let include = (entry["include"] as? [String] ?? []).compactMap(Pattern.init)
            guard !include.isEmpty else { return nil }
            return Rule(include: include, exclude: (entry["exclude"] as? [String] ?? []).compactMap(Pattern.init), action: action,
                        parameter: parameter, prependScheme: entry["prepend_scheme"] as? String,
                        template: entry["redirect_url_template"] as? String)
        }
    }

    /// The bundled rules (`<resources>/debounce.json`); none if the file is missing.
    public init(resources: URL) {
        self.init(json: (try? Data(contentsOf: resources.appendingPathComponent("debounce.json"))) ?? Data("[]".utf8))
    }

    /// Where a navigation to `url` really goes, if `url` is a known tracking redirector; nil otherwise.
    /// Chains (a redirector's destination is another one) are followed up to five hops.
    public func destination(for url: URL) -> URL? {
        var current = url
        var hops = 0
        while hops < 5, let next = step(current) {
            current = next
            hops += 1
        }
        return hops > 0 ? current : nil
    }

    private func step(_ url: URL) -> URL? {
        for rule in rules where rule.include.contains(where: { $0.matches(url) }) && !rule.exclude.contains(where: { $0.matches(url) }) {
            guard var text = extract(rule, from: url) else { continue }
            if let scheme = rule.prependScheme, !text.lowercased().hasPrefix("http://"), !text.lowercased().hasPrefix("https://") {
                text = scheme + "://" + text
            }
            guard let destination = URL(string: text), let scheme = destination.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", let host = destination.host, !host.isEmpty,
                  destination != url else { continue }
            // Not to the redirector's own site (Brave: same-site debouncing gains nothing and breaks flows).
            if SiteKey.registrableDomain(host.lowercased()) == SiteKey.registrableDomain(url.host?.lowercased() ?? "") { continue }
            return destination
        }
        return nil
    }

    private func extract(_ rule: Rule, from url: URL) -> String? {
        switch rule.action {
        case "redirect", "base64,redirect":
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let value = items.first(where: { $0.name == rule.parameter })?.value, !value.isEmpty else { return nil }
            if rule.action == "redirect" { return value }
            var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            return Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) }
        case "regex-path", "regex-path-template":
            guard let regex = try? NSRegularExpression(pattern: rule.parameter) else { return nil }
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
            let range = NSRange(path.startIndex..., in: path)
            guard let match = regex.firstMatch(in: path, range: range), match.numberOfRanges > 1 else { return nil }
            var groups: [String] = []
            for index in 1..<match.numberOfRanges {
                guard let groupRange = Range(match.range(at: index), in: path) else { return nil }
                groups.append(String(path[groupRange]))
            }
            if rule.action == "regex-path-template", var template = rule.template {
                for (index, group) in groups.enumerated().reversed() { template = template.replacingOccurrences(of: "$\(index + 1)", with: group) }
                return template
            }
            // The captured path is URL-encoded in some trackers (`https%3A%2F%2F…`).
            let joined = groups.joined()
            return joined.removingPercentEncoding.flatMap { $0.contains("://") || rule.prependScheme != nil ? $0 : nil } ?? joined
        default:
            return nil
        }
    }
}
