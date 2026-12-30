import Foundation

/// The filter-list rules that need WebKit's `redirect` action, which an app gets through
/// `ActiveActions` (SPI) and nothing else does:
///
/// - **`$redirect=<resource>`** (uBlock Origin): the request is answered with a stand-in
///   (`StandIn`) instead of failing. Converted into `redirect` rules with
///   `"extension-path"` that go at the **top of every list of the component**
///   (`RuleBuilder.build`): within one WebKit list the first matching action decides
///   (a redirect before a block wins, an exception after both clears both), and across
///   lists the order is not defined, so every list that could block the request must offer
///   the redirect first. The rule's usual conversion (`UblockSyntax`: a block, or AdGuard's
///   stub scriptlet on the rule's sites) stays further down, so where WebKit does not apply
///   redirect actions the result is what it was before. `$redirect-rule` (a stand-in only
///   if another rule blocks) has no WebKit form and keeps its old conversion.
/// - **`$removeparam=<name>`** (literal names; no value: the whole query): a `redirect`
///   rule with `query-transform.remove-parameters`, in a **list of its own** with its
///   `@@…$removeparam` exceptions, so those exceptions reach only removals. A removal never
///   unblocks anything: the changed request goes through the lists again (measured). Regex
///   and `~name` forms are left out.
///
/// Rules are converted with AdGuard's converter as block rules of the same pattern and
/// options (so `$domain`, `$third-party`, resource types behave as for any rule), then the
/// action is replaced.
enum RedirectRules {
    enum Kind: Hashable, Sendable {
        /// The stand-in file (`StandIn.resources`).
        case standIn(String)
        /// The parameter to remove; nil: the whole query.
        case removeParameter(String?)
    }

    struct Rule: Hashable, Sendable {
        var kind: Kind
        /// The rule as an AdGuard-syntax block (or `@@` exception) rule with the same pattern and options.
        var rule: String
        var exception: Bool
        /// A `$badfilter` twin: cancels the rule with the same text otherwise.
        var badfilter: Bool
    }

    struct Output: Sendable {
        /// Comma-separated rule objects, to put first in every list of the component.
        var redirects: Data
        var redirectCount: Int
        /// A whole WebKit list (JSON array): parameter removals and their exceptions; nil if none.
        var parameters: Data?
        var parameterCount: Int
    }

    private static let cosmeticMarkers = ["##", "#@#", "#?#", "#@?#", "#$#", "#@$#", "#%#", "#@%#", "#$?#", "#@$?#", "$$", "$@$"]

    /// nil for a line that is not a `$redirect=` (with a stand-in) or `$removeparam` rule.
    static func parse(_ line: String) -> Rule? {
        guard line.contains("$"), line.contains("redirect=") || line.contains("removeparam"),
              !cosmeticMarkers.contains(where: { line.contains($0) }), !(line.hasPrefix("/") && line.hasSuffix("/")),
              let dollar = line.lastIndex(of: "$") else { return nil }
        let exception = line.hasPrefix("@@")
        let pattern = String(line[..<dollar])
        var kind: Kind?
        var badfilter = false
        var kept: [String] = []
        var positiveSites = false
        for token in line[line.index(after: dollar)...].split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = parts[0], value = parts.count > 1 ? parts[1] : nil
            switch name {
            case "redirect":
                guard kind == nil, let value, let file = StandIn.file(for: value) else { return nil }
                kind = .standIn(file)
            case "redirect-rule":
                return nil   // only if another rule blocks: no WebKit form (old conversion stays)
            case "removeparam":
                guard kind == nil else { return nil }
                if let value, !value.isEmpty {
                    // Regex (`/…/`), inverted (`~name`) or several names: no WebKit form.
                    guard !value.hasPrefix("/"), !value.hasPrefix("~"), !value.contains("|"),
                          value.allSatisfy({ $0.isLetter || $0.isNumber || "_-.[]".contains($0) }) else { return nil }
                    kind = .removeParameter(value)
                } else {
                    kind = .removeParameter(nil)
                }
            case "badfilter":
                badfilter = true
            default:
                if name == "domain" || name == "from", let value {
                    positiveSites = value.split(separator: "|").contains { !$0.hasPrefix("~") }
                }
                kept.append(token)
            }
        }
        guard let kind else { return nil }
        if case .standIn = kind {
            // `@@…$redirect` (cancel only the stand-in) has no WebKit form; `*$script,redirect=noopjs`
            // without a site would answer every script of every page with a stand-in.
            if exception { return nil }
            let bare = pattern.isEmpty || pattern == "*" || pattern == "|" || pattern == "||"
            if bare && !positiveSites { return nil }
        }
        let base = pattern + (kept.isEmpty ? "" : "$" + kept.joined(separator: ","))
        // uBO-only options (`3p`, `~object`, `strict3p`, `reason=` …) become AdGuard's.
        let adapted = UblockSyntax.adapt(base)
        guard adapted.count == 1, let rule = adapted.first, !rule.isEmpty else { return nil }
        return Rule(kind: kind, rule: rule, exception: exception, badfilter: badfilter)
    }

    // MARK: - Kite's own stand-ins (Firefox's SmartBlock)

    /// A library URL Kite answers with a stand-in **when the lists block it anyway**, as Firefox's
    /// SmartBlock shims do (`onlyIfBlockedByETP`): blocking an A/B-testing library outright makes
    /// pages that call into it throw (`window.optimizely.get is not a function`), which aborts the rest
    /// of their inline script. Requests on `host` (or below) whose path starts with `path`, scripts only.
    struct StandInSite: Hashable, Sendable {
        var host: String
        var path: String
        var file: String
    }

    /// Firefox's own matches (`browser/extensions/webcompat/data/shims.js`, "Optimizely"). With the bundled
    /// lists only `/public/` qualifies (EasyPrivacy `||optimizely.com/public/`: Optimizely's Performance Edge
    /// snippet); uBlock filters lift Peter Lowe's `||optimizely.com^`, so `/js/` (the classic snippet) loads.
    static let kiteStandIns: [StandInSite] = [
        StandInSite(host: "cdn.optimizely.com", path: "/js/", file: "optimizely.js"),
        StandInSite(host: "cdn.optimizely.com", path: "/public/", file: "optimizely.js"),
    ]

    /// The `$redirect` rules for `sites` that `lines` (a component's prepared rules, AdGuard syntax) allow.
    ///
    /// A site gets one only where the lists already block every script it covers, and no exception the
    /// redirect would miss can reach it, so it never replaces a script the lists would let through:
    ///
    /// - **Covered:** a block `||D^` or `||D/path` (a literal prefix of the site's path), with the site's
    ///   host equal to D or below it; only `$third-party` / `$3p` / `$important` allowed (the redirect then
    ///   carries `$third-party` too), and not cancelled by its `$badfilter`.
    /// - **Exceptions:** the redirect goes first in every list, but an exception clears it only in its own
    ///   list (`RuleBuilder.wildcardShards` gives each list the exceptions its blocks need). Exceptions with
    ///   no wildcard after a literal host are in every list, so they clear it everywhere. A wildcard one
    ///   anchored to a related host (`@@||cdn.optimizely.com/public/*.json/tag.js$domain=mobile.de`) is
    ///   only in the wildcard list: if it can match a script under the site's path, the redirect leaves out
    ///   its sites (`$domain=~mobile.de`: there everything stays as the lists decide), or, for one without
    ///   `$domain=` sites, the site gets no redirect.
    static func kiteRules(for lines: [String], sites: [StandInSite] = kiteStandIns) -> [Rule] {
        guard !sites.isEmpty else { return [] }
        // Hosts may carry a port (`||localhost:8080^`): related by name, a block with a port covers only that port.
        func name<S: StringProtocol>(_ host: S) -> Substring { host.split(separator: ":", maxSplits: 1).first.map { Substring($0) } ?? Substring(host) }
        func port<S: StringProtocol>(_ host: S) -> Substring? { host.firstIndex(of: ":").map { Substring(host[host.index(after: $0)...]) } }
        func below(_ host: Substring, _ parent: Substring) -> Bool { host == parent || host.hasSuffix("." + parent) }
        func related(_ host: Substring, to site: String) -> Bool { below(name(host), name(site)) || below(name(site), name(host)) }
        func touches(_ host: Substring) -> Bool { sites.contains { related(host, to: $0.host) } }
        func isHostCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "." || c == "-" || c == "_" || c == ":" }
        /// `||host…` → (host, the rest of the pattern, options).
        func split(_ rule: Substring) -> (host: Substring, rest: Substring, options: [Substring])? {
            let dollar = rule.firstIndex(of: "$") ?? rule.endIndex
            let pattern = rule[..<dollar]
            let hostEnd = pattern.firstIndex { !isHostCharacter($0) } ?? pattern.endIndex
            let host = pattern[..<hostEnd]
            guard !host.isEmpty, touches(host) else { return nil }
            let options = dollar < rule.endIndex ? rule[rule.index(after: dollar)...].split(separator: ",") : []
            return (host, pattern[hostEnd...], options)
        }
        // Blocks on a related host: (host, literal path prefix, third-party only, badfilter key).
        var blocks: [(host: Substring, path: Substring, thirdParty: Bool, key: String)] = []
        var cancelled = Set<String>()
        // Wildcard exceptions anchored to a related host: (host, literal path before the wildcard, options).
        var wildExceptions: [(host: Substring, literal: Substring, options: [Substring])] = []
        // Only lines naming a site's domain (its last two labels) can matter: no parsing for the rest.
        let keys = Set(sites.map { name($0.host).split(separator: ".").suffix(2).joined(separator: ".") })
        for line in lines where keys.contains(where: { line.contains($0) }) {
            if line.hasPrefix("||") {
                guard var (host, rest, options) = split(line.dropFirst(2)) else { continue }
                // `^` alone (or nothing): every path; else a literal path (no wildcard, separator or anchor).
                if rest == "^" { rest = "" }
                guard rest.isEmpty || (rest.hasPrefix("/") && !rest.contains { "*^|".contains($0) }) else { continue }
                let badfilter = options.contains("badfilter")
                options.removeAll { $0 == "badfilter" }
                let key = "\(host)\(rest)$" + options.sorted().joined(separator: ",")
                if badfilter { cancelled.insert(key); continue }
                guard options.allSatisfy({ $0 == "third-party" || $0 == "3p" || $0 == "important" }) else { continue }
                blocks.append((host, rest, options.contains("third-party") || options.contains("3p"), key))
            } else if line.hasPrefix("@@||") {
                guard let (host, pattern, options) = split(line.dropFirst(4)) else { continue }
                var rest = pattern
                while rest.last == "*" { rest = rest.dropLast() }
                guard rest.contains("*") else { continue }   // no wildcard: in every list
                wildExceptions.append((host, rest.prefix { $0 != "*" && $0 != "^" && $0 != "|" }, options))
            }
        }
        let types: Set<Substring> = ["script", "image", "stylesheet", "subdocument", "xmlhttprequest", "media", "font", "object", "other",
                                     "ping", "websocket", "webrtc", "document", "popup", "elemhide", "generichide", "specifichide",
                                     "content", "jsinject", "urlblock", "extension", "xhr", "css", "frame", "doc", "ehide", "ghide", "shide"]
        var rules: [Rule] = []
        for site in sites {
            let covering = blocks.filter {
                below(name(site.host), name($0.host)) && (port($0.host) == nil || port($0.host) == port(site.host))
                    && site.path.hasPrefix($0.path) && !cancelled.contains($0.key)
            }
            guard !covering.isEmpty else { continue }
            var excluded: [Substring] = []
            var reached = false
            for exception in wildExceptions {
                // Only for other resource types (`$image`, `$xhr` …): cannot match a script.
                let named = exception.options.filter { types.contains($0) }
                if !named.isEmpty, !named.contains("script") { continue }
                if exception.options.contains("~script") { continue }
                // The same host with a literal path that leaves the site's path: cannot match either.
                if exception.host == site.host, exception.literal.hasPrefix("/"),
                   !exception.literal.hasPrefix(site.path), !site.path.hasPrefix(exception.literal) { continue }
                // It can: leave its sites out of the redirect, or the whole site when it has none.
                let domains = exception.options.compactMap { option -> [Substring]? in
                    guard option.hasPrefix("domain=") || option.hasPrefix("from=") else { return nil }
                    return option[option.index(after: option.firstIndex(of: "=")!)...].split(separator: "|")
                }.flatMap { $0 }
                guard !domains.isEmpty, domains.allSatisfy({ !$0.hasPrefix("~") && !$0.contains("/") }) else { reached = true; break }
                excluded += domains
            }
            guard !reached else { continue }
            // Unconditional if any covering block is; else only for third-party requests, like the block.
            var options = ["script"]
            if covering.allSatisfy(\.thirdParty) { options.append("third-party") }
            if !excluded.isEmpty {
                var seen = Set<Substring>()
                options.append("domain=" + excluded.filter { seen.insert($0).inserted }.map { "~" + $0 }.joined(separator: "|"))
            }
            let rule = "||\(site.host)\(site.path)$" + options.joined(separator: ",")
            rules.append(Rule(kind: .standIn(site.file), rule: rule, exception: false, badfilter: false))
        }
        return rules
    }

    /// Converts the collected rules (badfilter twins cancel their rule).
    static func convert(_ collected: [Rule]) throws -> Output {
        let cancelled = Set(collected.filter(\.badfilter).map { Rule(kind: $0.kind, rule: $0.rule, exception: $0.exception, badfilter: false) })
        var seen = Set<Rule>()
        let rules = collected.filter { !$0.badfilter && !cancelled.contains($0) && seen.insert($0).inserted }

        var redirects = Data()
        var redirectCount = 0
        var standIns: [String: [String]] = [:]
        var removals: [String: [String]] = [:]   // parameter ("" = the whole query) → rules
        var removalExceptions: [String] = []
        for rule in rules {
            switch rule.kind {
            case .standIn(let file): standIns[file, default: []].append(rule.rule)
            case .removeParameter(let name):
                if rule.exception { removalExceptions.append(rule.rule) } else { removals[name ?? "", default: []].append(rule.rule) }
            }
        }
        for (file, group) in standIns.sorted(by: { $0.key < $1.key }) {
            let action: [String: Any] = ["type": "redirect", "redirect": ["extension-path": "/" + file]]
            for entry in try converted(group, action: action) {
                if !redirects.isEmpty { redirects.append(UInt8(ascii: ",")) }
                redirects.append(entry)
                redirectCount += 1
            }
        }
        var parameterEntries: [Data] = []
        for (name, group) in removals.sorted(by: { $0.key < $1.key }) {
            let transform: [String: Any] = name.isEmpty ? ["query": ""] : ["query-transform": ["remove-parameters": [name]]]
            parameterEntries += try converted(group, action: ["type": "redirect", "redirect": ["transform": transform]])
        }
        if !parameterEntries.isEmpty, !removalExceptions.isEmpty {
            parameterEntries += try converted(removalExceptions, action: nil)
        }
        var parameters: Data?
        if !parameterEntries.isEmpty {
            var list = Data("[".utf8)
            for (index, entry) in parameterEntries.enumerated() {
                if index > 0 { list.append(UInt8(ascii: ",")) }
                list.append(entry)
            }
            list.append(UInt8(ascii: "]"))
            parameters = list
        }
        return Output(redirects: redirects, redirectCount: redirectCount, parameters: parameters, parameterCount: parameterEntries.count)
    }

    /// The converter's WebKit rules for `rules`; each `block` action replaced by `action`
    /// (nil: exceptions, kept as `ignore-previous-rules`). Other actions are dropped.
    private static func converted(_ rules: [String], action: [String: Any]?) throws -> [Data] {
        guard !rules.isEmpty else { return [] }
        let result = try FilterTool.convert(rules)
        guard result.safariRules > 0,
              let entries = try JSONSerialization.jsonObject(with: result.safariJSON) as? [[String: Any]] else { return [] }
        var out: [Data] = []
        for var entry in entries {
            guard let type = (entry["action"] as? [String: Any])?["type"] as? String else { continue }
            if let action {
                guard type == "block" else { continue }
                entry["action"] = action
            } else {
                guard type == "ignore-previous-rules" else { continue }
            }
            out.append(try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]))
        }
        return out
    }
}
