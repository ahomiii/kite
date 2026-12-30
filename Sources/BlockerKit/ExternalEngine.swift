import Foundation

/// What an engine BlockerKit doesn't drive needs to block with Kite's lists and Kite's own rules. Kite's
/// Chromium tabs run uBlock Origin (docs/chromium-engine.md, "Ad blocking"; `ChromiumBlocker` in the app),
/// configured from this: the same filter lists (`filterLists`), Kite's rules in uBlock Origin's syntax
/// (`localRules`), the cookie list's refusals only (`cookieRefusals`), and "Remove tracking from links"
/// as `$removeparam` / `$urlskip` filters (`trackingParameterFilters`, `debounceFilters`).
///
/// Counts and per-site switches go through `ContentBlocker` (`noteBlockedRequests(_:in:)`,
/// `disabledSites(isPrivate:)`, `onSiteBlockingChanged`).
public enum ExternalBlocking {
    public struct FilterList: Sendable, Equatable {
        public let id: String
        public let name: String
        public let url: URL
        /// `ads` (always on), `cookies` ("Block cookie banners") or `cname` ("Block cloaked trackers").
        public let component: String
        /// Only its rules that refuse consent count (`cookieRefusals(fromList:)`): uBlock Origin's cookie list.
        public let refusalsOnly: Bool
    }

    public static let ads = FilterCatalog.ads
    public static let cookies = FilterCatalog.cookies
    public static let cname = FilterCatalog.cname

    /// Every list BlockerKit blocks with, in its order.
    public static var filterLists: [FilterList] {
        FilterCatalog.lists.map {
            FilterList(id: $0.id, name: $0.name, url: $0.url, component: $0.minimizeHosts ? FilterCatalog.cname : $0.component,
                       refusalsOnly: $0.rejectOnly)
        }
    }

    // MARK: Lists as downloaded

    /// The latest download of a list (`FilterList.id`), nil before BlockerKit first downloaded it
    /// (the bundled data holds only converted rules).
    @MainActor
    public static func downloadedList(_ id: String) -> String? {
        guard let paths = ContentBlocker.shared.storagePaths,
              let data = try? Data(contentsOf: paths.lists.appendingPathComponent("\(id).txt")) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The rules of uBlock Origin's cookie-notice list that refuse consent (`CookieRejectFilter`: reject /
    /// necessary-only clicks and stored refusals, never an accept), from the list's text. Its `!#if` / `!#else`
    /// / `!#endif` lines stay so uBlock Origin evaluates them for its own platform; `!#include` lines go.
    public static func cookieRefusals(fromList text: String) -> [String] {
        var out: [String] = []
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("!#if") || trimmed.hasPrefix("!#else") || trimmed.hasPrefix("!#endif") {
                out.append(trimmed)
            } else if let kept = CookieRejectFilter.keep(trimmed) {
                out.append(kept)
            }
        }
        // Conditional blocks left empty by the filter are dropped (an `!#if` directly followed by its `!#endif`).
        var compact: [String] = []
        for line in out {
            if line.hasPrefix("!#endif"), let last = compact.last, last.hasPrefix("!#if") { compact.removeLast(); continue }
            compact.append(line)
        }
        return compact
    }

    // MARK: Kite's own rules

    /// Kite's `local-rules.txt` (the bundled copy BlockerKit runs) in uBlock Origin's syntax.
    @MainActor
    public static func localRules() -> [String] {
        guard let paths = ContentBlocker.shared.storagePaths,
              let text = try? String(contentsOf: paths.resources.appendingPathComponent("local-rules.txt"), encoding: .utf8)
        else { return [] }
        return ublockRules(fromAdGuard: text)
    }

    /// AdGuard-syntax rules as uBlock Origin takes them: `#%#//scriptlet('name', 'arg')` becomes
    /// `##+js(name, arg)` (AdGuard's `ubo-` names lose the prefix), `#@%#//scriptlet(…)` its exception;
    /// AdGuard's raw JavaScript (`#%#` without a scriptlet) and its CSS injection (`#$#`) are left out,
    /// everything else (network rules, `##`, `#?#`, comments) stays as it is.
    public static func ublockRules(fromAdGuard text: String) -> [String] {
        var out: [String] = []
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            for (marker, ubo) in [("#@%#//scriptlet(", "#@#+js("), ("#%#//scriptlet(", "##+js(")] {
                guard let range = trimmed.range(of: marker) else { continue }
                guard trimmed.hasSuffix(")"),
                      let arguments = adGuardArguments(String(trimmed[range.upperBound..<trimmed.index(before: trimmed.endIndex)])),
                      var name = arguments.first, !name.isEmpty else { return }
                if name.hasPrefix("ubo-") { name.removeFirst(4) }
                let rest = arguments.dropFirst().map { $0.replacingOccurrences(of: ",", with: "\\,") }
                out.append(String(trimmed[..<range.lowerBound]) + ubo + ([name] + rest).joined(separator: ", ") + ")")
                return
            }
            if trimmed.contains("#%#") || trimmed.contains("#@%#") || trimmed.contains("#$#") || trimmed.contains("#@$#") { return }
            out.append(trimmed)
        }
        return out
    }

    /// `'a', "b", 'c\'d'` → ["a", "b", "c'd"]; nil when it isn't a list of quoted strings.
    static func adGuardArguments(_ text: String) -> [String]? {
        var out: [String] = []
        var index = text.startIndex
        func skipSpaces() { while index < text.endIndex, text[index] == " " { index = text.index(after: index) } }
        while true {
            skipSpaces()
            guard index < text.endIndex else { return out }
            let quote = text[index]
            guard quote == "'" || quote == "\"" else { return nil }
            index = text.index(after: index)
            var value = ""
            var closed = false
            while index < text.endIndex {
                let c = text[index]
                if c == "\\", text.index(after: index) < text.endIndex {
                    index = text.index(after: index)
                    value.append(text[index])
                } else if c == quote {
                    closed = true
                    index = text.index(after: index)
                    break
                } else {
                    value.append(c)
                }
                index = text.index(after: index)
            }
            guard closed else { return nil }
            out.append(value)
            skipSpaces()
            guard index < text.endIndex else { return out }
            guard text[index] == "," else { return nil }
            index = text.index(after: index)
        }
    }

    // MARK: Remove tracking from links

    /// `QueryFilter`'s parameters as uBlock Origin `$removeparam` filters on page loads (`$doc`). Unsubscribe and
    /// "view this e-mail" pages keep the two parameters they read. Unlike WebKit's list these act on every page
    /// load, not only cross-site ones: uBlock Origin can't tell a navigation's initiator.
    public static func trackingParameterFilters() -> [String] {
        var out = (QueryFilter.parameters + QueryFilter.campaignParameters + QueryFilter.unsubscribeParameters)
            .map { "$doc,removeparam=\($0)" }
        for name in QueryFilter.unsubscribeParameters {
            for mark in QueryFilter.unsubscribeMarks { out.append("@@*\(mark)*$doc,removeparam=\(name)") }
        }
        return out
    }

    /// The bundled debounce rules (`debounce.json`, `Debouncer`) as uBlock Origin `$urlskip` filters.
    @MainActor
    public static func debounceFilters() -> [String] {
        guard let paths = ContentBlocker.shared.storagePaths,
              let data = try? Data(contentsOf: paths.resources.appendingPathComponent("debounce.json")) else { return [] }
        return debounceFilters(json: data)
    }

    /// Brave's debounce rules as uBlock Origin `$urlskip` filters (top-level page loads): `redirect` takes the
    /// parameter (`?url`), `base64,redirect` decodes it (`-safebase64`), `regex-path` with one capture group
    /// becomes a regex step on the URL (then `-uricomponent`, and `+https` for `prepend_scheme`).
    /// Left out as in `Debouncer`: rules behind a Brave preference (de-AMP); and what uBlock Origin can't
    /// express: templates, several capture groups, `exclude` lists, patterns without a host. uBlock Origin
    /// doesn't check that the destination is on another site (`Debouncer` does).
    public static func debounceFilters(json data: Data) -> [String] {
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        var out: [String] = []
        for entry in entries {
            guard entry["pref"] == nil, let action = entry["action"] as? String,
                  let parameter = entry["param"] as? String, !parameter.isEmpty,
                  (entry["exclude"] as? [String] ?? []).isEmpty else { continue }
            var steps: [String]
            switch action {
            case "redirect": steps = ["?" + parameter]
            case "base64,redirect": steps = ["?" + parameter, "-safebase64"]
            case "regex-path":
                guard let regex = urlRegex(fromPathRegex: parameter) else { continue }
                steps = ["/" + regex + "/", "-uricomponent"]
            default: continue
            }
            if let scheme = entry["prepend_scheme"] as? String, !scheme.isEmpty { steps.append("+https") }
            // A filter option's value ends at `,`; `$` would start the options again.
            guard !steps.contains(where: { $0.contains(",") || $0.contains("$") || $0.contains(" ") }) else { continue }
            for include in entry["include"] as? [String] ?? [] {
                guard let pattern = ublockPattern(fromMatchPattern: include) else { continue }
                out.append("\(pattern)$doc,urlskip=\(steps.joined(separator: " "))")
            }
        }
        return out
    }

    /// `*://*.example.com/r?*` → `||example.com/r?*`; `*://www.example.com/click-` → `||www.example.com/click-|`.
    static func ublockPattern(fromMatchPattern text: String) -> String? {
        guard let schemeEnd = text.range(of: "://") else { return nil }
        let scheme = text[..<schemeEnd.lowerBound]
        guard scheme == "*" || scheme == "http" || scheme == "https" else { return nil }
        let rest = text[schemeEnd.upperBound...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var host = String(rest[..<slash]).lowercased()
        if host.hasPrefix("*.") { host.removeFirst(2) }
        guard !host.isEmpty, !host.contains("*") else { return nil }
        let path = rest[slash...].isEmpty ? "/*" : String(rest[slash...])
        let start = scheme == "*" ? "||" : "|\(scheme)://"
        return start + host + path + (path.hasSuffix("*") ? "" : "|")
    }

    /// A path regex with one capture group (`^/c/s/(.*)$`) as one on the whole URL, without a trailing `$`
    /// (uBlock Origin's option syntax): `^https?://[^/]+/c/s/(.*)`.
    static func urlRegex(fromPathRegex path: String) -> String? {
        var body = path
        guard body.hasPrefix("^/") else { return nil }
        body.removeFirst()
        if body.hasSuffix("$") {
            body.removeLast()
            // Dropping `$` keeps the match only when what precedes it is greedy to the end.
            guard body.hasSuffix(".*") || body.hasSuffix("(.*)") else { return nil }
        }
        let groups = body.components(separatedBy: "(").count - 1 - body.components(separatedBy: "(?").count + 1
        guard groups == 1 else { return nil }
        return "^https?://[^/]+" + body
    }
}
