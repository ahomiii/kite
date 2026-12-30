import Foundation

/// Rewrites uBlock Origin-only filter syntax into the AdGuard syntax that the vendored
/// converter and the advanced-rule index understand, before conversion. Without it these rules
/// were dropped (or mis-parsed) silently:
///
/// - **Scriptlets** `##+js(name, args)`: a builtin uBO scriptlet becomes
///   `#%#//scriptlet('ubo:<name>', args…)`: uBO's own code for it (vendored, `ScriptLibrary`)
///   runs with the arguments exactly as uBO parses them, as in uBlock Origin and Brave.
///   AdGuard's `ubo-<name>` aliases were used for these before; they read the arguments
///   by position only, so rules with uBO's named options (`propsToMatch, /player/`,
///   `condition, x`, `includes`, `sedCount`, …) matched nothing, lost the option or were
///   dropped (75 response-pruning rules, YouTube's among them, and 70 `rmnt` rules matched
///   nothing), as were the 183 rules for scriptlets AdGuard does not have (`json-edit`,
///   `trusted-edit-inbound-object`, `trusted-prevent-dom-bypass`, …). A name uBO resolves to a redirect resource instead
///   (`nofab`, `popads-dummy`, …) still maps to AdGuard's scriptlet of that kind.
/// - **HTML filters** `##^script:has-text(x)`: WebKit cannot filter the response body;
///   `remove-node-text` removes the same inline script before it runs.
/// - **`:remove-attr()` / `:remove-class()`**: the scriptlets of the same name.
/// - **`$redirect=` / `$redirect-rule=`**: WebKit cannot redirect to a stub, so the rule
///   becomes a plain block (noop resources) or a block plus AdGuard's stub as a
///   scriptlet on the rule's sites (`google-ima.js` → `google-ima3`, …). Named stubs
///   without a site list or without an AdGuard equivalent stay unconverted: blocking
///   those with nothing in their place is what breaks pages.
/// - **`$denyallow=`**: the rule without it, plus one exception per allowed host. These
///   exceptions must lift only that rule (in uBO an allowed host is still blocked by every
///   other filter), so `RuleBuilder` converts each such group on its own and puts it at
///   the top of the WebKit list, before any other rule (`denyallowGroup`). Mixed into the
///   list's exceptions they lifted EasyPrivacy's and Peter Lowe's blocks too: fandom.com,
///   reuters.com, telegraph.co.uk, … loaded scorecardresearch, quantserve, GTM, outbrain.
/// - `$~object`, `$reason=`, `$strict1p` / `$strict3p` next to `1p` / `3p`: dropped
///   from the options (no WebKit equivalent; the rule is otherwise valid).
///
/// Everything else is returned unchanged.
enum UblockSyntax {
    /// The rule as zero or more AdGuard-syntax rules.
    static func adapt(_ rule: String) -> [String] {
        let utf8 = rule.utf8
        if utf8.count < 6 { return [rule] }
        if contains(utf8, "+js(") { return scriptlet(rule) ?? [rule] }
        if contains(utf8, "#^") { return htmlFilter(rule) ?? [rule] }
        if contains(utf8, ":remove-") { return removeOperator(rule) ?? [rule] }
        if contains(utf8, "$"),
           contains(utf8, "redirect") || contains(utf8, "denyallow=") || contains(utf8, "object")
            || contains(utf8, "strict") || contains(utf8, "reason=") {
            return network(rule) ?? [rule]
        }
        return [rule]
    }

    /// A `$denyallow` rule as its block rule plus the exceptions for the allowed hosts.
    /// `key`: the block rule without `badfilter`, so a `$badfilter` twin cancels the group.
    struct DenyallowGroup: Equatable, Sendable {
        var key: String
        var rules: [String]
        var isBadfilter: Bool
    }

    /// nil for any rule without `$denyallow` (and for one with no AdGuard form: `adapt`
    /// drops those).
    static func denyallowGroup(_ rule: String) -> DenyallowGroup? {
        let utf8 = rule.utf8
        guard utf8.count >= 6, contains(utf8, "denyallow="), contains(utf8, "$"), !rule.hasPrefix("@@"),
              !cosmeticMarkers.contains(where: { rule.contains($0) }) else { return nil }
        // Options this file does not rewrite (uBO's `_____` no-op, …): the converter expands
        // `$denyallow` itself, so the rule goes to the isolated conversion as written.
        let output = network(rule) ?? [rule]
        if output.isEmpty { return nil }
        guard let block = output.first, let dollar = block.lastIndex(of: "$") else { return nil }
        let tokens = block[block.index(after: dollar)...].split(separator: ",", omittingEmptySubsequences: false)
        let kept = tokens.filter { $0 != "badfilter" }
        let key = String(block[..<dollar]) + (kept.isEmpty ? "" : "$" + kept.joined(separator: ","))
        return DenyallowGroup(key: key, rules: output, isBadfilter: kept.count != tokens.count)
    }

    /// The name prefix of a rule that runs uBlock Origin's own scriptlet (`ubo:set-constant`).
    static let uboPrefix = "ubo:"

    /// Scriptlet rules a list without trusted status may not carry (after `adapt`).
    static func isTrustedScriptlet(_ rule: String) -> Bool {
        guard let range = rule.range(of: "//scriptlet(") else { return rule.contains("+js(trusted-") }
        // The name as the engine reads it (`ScriptletCall`, which skips commas and spaces
        // before it: `//scriptlet(,'trusted-…')` runs `trusted-…`; the index keeps only calls
        // whose name the converter reads the same way). A call it cannot parse counts as
        // trusted, so a list without trusted status drops it.
        guard let name = ScriptletCall.parse(rule[range.lowerBound...])?.name else { return true }
        if name.hasPrefix(uboPrefix) {
            // uBO's own list of scriptlets that need a trusted list (not all are named `trusted-`).
            let ubo = name.dropFirst(uboPrefix.count)
            return UboScriptletTable.trusted.contains(String(ubo)) || ubo.hasPrefix("trusted-")
        }
        return name.hasPrefix("trusted-") || name.hasPrefix("ubo-trusted-")
    }

    private static func contains(_ haystack: String.UTF8View, _ needle: StaticString) -> Bool {
        needle.withUTF8Buffer { pattern in
            guard let first = pattern.first, haystack.count >= pattern.count else { return false }
            let found = haystack.withContiguousStorageIfAvailable { bytes -> Bool in
                var index = 0
                let last = bytes.count - pattern.count
                while index <= last {
                    if bytes[index] == first {
                        var offset = 1
                        while offset < pattern.count, bytes[index + offset] == pattern[offset] { offset += 1 }
                        if offset == pattern.count { return true }
                    }
                    index += 1
                }
                return false
            }
            return found ?? String(decoding: Array(haystack), as: UTF8.self).contains(String(decoding: pattern, as: UTF8.self))
        }
    }

    // MARK: - Scriptlets

    private static func scriptlet(_ rule: String) -> [String]? {
        let exception: Bool
        let marker: Range<String.Index>
        if let range = rule.range(of: "#@#+js(") { exception = true; marker = range }
        else if let range = rule.range(of: "##+js(") { exception = false; marker = range }
        else { return nil }
        guard rule.hasSuffix(")") else { return [] }
        let domains = String(rule[..<marker.lowerBound])
        // A regex in the site list (`/re/##+js(...)`) has no AdGuard form.
        if domains.contains("/") { return [] }
        var arguments = splitArguments(String(rule[marker.upperBound..<rule.index(before: rule.endIndex)]))
        while let last = arguments.last, last.isEmpty, arguments.count > 1 { arguments.removeLast() }
        guard var name = arguments.first, !name.isEmpty else { return nil }   // `#@#+js()`: left to the converter
        if name.hasSuffix(".js") { name.removeLast(3) }
        // `site>>` (uBO's ancestor context): the rule is for the frames below `site`, at any depth,
        // not for `site`'s own document. Those sites go to a rule of their own under encoded names
        // (`ancestorDomain`) that only a subframe's ancestor lookup asks for (`AdvancedEngine`).
        let sites = ancestorSplit(domains)
        var targets: [String] = []
        if let plain = sites.plain { targets.append(plain) }
        if let ancestors = sites.ancestors { targets.append(ancestors) }
        // A builtin uBO scriptlet: uBO's own code runs it, with the arguments as written
        // (an exception names the same canonical scriptlet and arguments, as in uBO).
        if let canonical = UboScriptletTable.canonical[name] {
            return targets.map {
                scriptletRule(domains: $0, exception: exception, name: uboPrefix + canonical, arguments: Array(arguments.dropFirst()))
            }
        }
        guard let (adguard, parameters) = adguardScriptlet(name, Array(arguments.dropFirst())) else { return [] }
        return targets.map { scriptletRule(domains: $0, exception: exception, name: adguard, arguments: parameters) }
    }

    // MARK: - Ancestor context (`site>>`)

    /// The suffix of the names `site>>` rules are stored under.
    static let ancestorSuffix = ".ancestor.blockerkit"

    /// The name a `site>>` rule is stored under: the site (`example.com`, `example.*`) hex-encoded
    /// as one label, so no real host, none of its parent domains and no `.*` form the engine derives
    /// from a host can equal it.
    static func ancestorDomain(_ site: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(site.utf8.count * 2)
        for byte in site.lowercased().utf8 { bytes.append(digits[Int(byte >> 4)]); bytes.append(digits[Int(byte & 15)]) }
        return String(decoding: bytes, as: UTF8.self) + ancestorSuffix
    }

    /// A scriptlet rule's site list split into its ordinary sites and its `site>>` sites (as
    /// `ancestorDomain` names). Excluded sites (`~site`) name the document the rule would run in,
    /// so both parts keep them: the engine applies them to ordinary sites, and the ancestor lookup
    /// to the frame's own host (`AdvancedEngine.addAncestorRules`).
    static func ancestorSplit(_ domains: String) -> (plain: String?, ancestors: String?) {
        guard domains.contains(">>") else { return (domains, nil) }
        var plain: [String] = [], ancestors: [String] = [], excluded: [String] = []
        for site in domains.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !site.isEmpty {
            if site.hasSuffix(">>") { ancestors.append(ancestorDomain(String(site.dropLast(2)))) }
            else if site.hasPrefix("~") { excluded.append(site) }
            else { plain.append(site) }
        }
        return (plain.isEmpty ? nil : (plain + excluded).joined(separator: ","),
                ancestors.isEmpty ? nil : (ancestors + excluded).joined(separator: ","))
    }

    /// The site names a host answers to in a rule's site list: the host, its parent domains and
    /// their `name.*` forms (AdGuard's and uBO's entity), as the engine derives them.
    static func siteCandidates(host: String) -> [String] {
        let host = host.lowercased()
        let labels = host.split(separator: ".")
        guard labels.count >= 2 else { return labels.isEmpty ? [] : [host] }
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return [host] }   // an IPv4 address
        var sites: [String] = []
        let registrable = SiteKey.registrableDomain(host)
        let suffixLength = registrable.split(separator: ".").count - 1   // labels of the public suffix
        for start in 0..<(labels.count - 1) {
            sites.append(labels[start...].joined(separator: "."))
            if suffixLength > 0, labels.count - start > suffixLength {
                sites.append(labels[start..<(labels.count - suffixLength)].joined(separator: ".") + ".*")
            }
        }
        return sites
    }

    /// The names a frame's `site>>` rules may be stored under for one ancestor host.
    static func ancestorCandidates(host: String) -> [String] {
        siteCandidates(host: host).map(ancestorDomain)
    }

    /// uBO's argument list: commas separate; an argument may be quoted with `'`, `"`
    /// or a backtick (the closing quote must be followed by a comma or the end);
    /// `\,` is a literal comma in an unquoted argument.
    static func splitArguments(_ text: String) -> [String] {
        let chars = Array(text)
        var arguments: [String] = []
        var index = 0
        let count = chars.count
        while index <= count {
            while index < count, chars[index] == " " || chars[index] == "\t" { index += 1 }
            if index >= count { arguments.append(""); break }
            let quote = chars[index]
            if quote == "'" || quote == "\"" || quote == "`" {
                var end = index + 1
                var closing: (quote: Int, next: Int)?
                while end < count {
                    if chars[end] == "\\" { end += 2; continue }
                    if chars[end] == quote {
                        var after = end + 1
                        while after < count, chars[after] == " " || chars[after] == "\t" { after += 1 }
                        if after == count || chars[after] == "," { closing = (end, after); break }
                    }
                    end += 1
                }
                if let closing {
                    var value = String(chars[(index + 1)..<closing.quote])
                    value = value.replacingOccurrences(of: "\\\(quote)", with: String(quote))
                    arguments.append(value)
                    if closing.next >= count { break }
                    index = closing.next + 1
                    continue
                }
            }
            var end = index
            while end < count, chars[end] != "," {
                end += chars[end] == "\\" && end + 1 < count ? 2 : 1
            }
            end = min(end, count)
            let value = String(chars[index..<end]).trimmingCharacters(in: .whitespaces)
            arguments.append(value.replacingOccurrences(of: "\\,", with: ","))
            if end >= count { break }
            index = end + 1
        }
        return arguments
    }

    /// `name, value` pairs after a scriptlet's positional arguments.
    private static func options(_ arguments: ArraySlice<String>) -> [String: String] {
        var result: [String: String] = [:]
        var index = arguments.startIndex
        while index + 1 < arguments.endIndex {
            result[arguments[index]] = arguments[index + 1]
            index += 2
        }
        return result
    }

    /// The AdGuard scriptlet for a uBO name that is not one of uBO's builtin scriptlets
    /// (`UboScriptletTable`): uBO resolves those to redirect resources (`nofab`,
    /// `popads-dummy`, `googletagservices_gpt`, …), which AdGuard Scriptlets has under
    /// `ubo-<name>`. The builtin names below only get here with a uBO build that lacks
    /// them. nil: no AdGuard equivalent (the rule is dropped).
    static func adguardScriptlet(_ name: String, _ arguments: [String]) -> (String, [String])? {
        switch name {
        case "replace-node-text", "rpnt", "trusted-replace-node-text", "trusted-rpnt":
            // uBO: node, pattern, replacement, [condition, text, …]; AdGuard: node, text, pattern, replacement.
            guard arguments.count >= 3 else { return nil }
            let extra = options(arguments.dropFirst(3))
            if extra["includes"] != nil || extra["excludes"] != nil { return nil }
            return ("trusted-replace-node-text", [arguments[0], extra["condition"] ?? "", arguments[1], arguments[2]])
        case "trusted-replace-argument":
            // uBO: method, index, value, [condition, pattern]; AdGuard: method, index, value, pattern.
            guard arguments.count >= 3 else { return nil }
            let condition = options(arguments.dropFirst(3))["condition"]
            return ("trusted-replace-argument", Array(arguments.prefix(3)) + (condition.map { [$0] } ?? []))
        case "trusted-replace-fetch-response", "trusted-rpfr": return ("trusted-replace-fetch-response", arguments)
        case "trusted-replace-xhr-response": return ("trusted-replace-xhr-response", arguments)
        case "trusted-replace-outbound-text", "trusted-rpot": return ("trusted-replace-outbound-text", arguments)
        case "trusted-set", "trusted-set-constant": return ("trusted-set-constant", arguments)
        case "trusted-set-attr", "trusted-set-cookie", "trusted-set-cookie-reload", "trusted-set-local-storage-item",
             "trusted-set-session-storage-item", "trusted-suppress-native-method", "trusted-click-element",
             "prevent-xhr", "prevent-window-open", "prevent-navigation":
            return (name, arguments)   // same name and arguments in AdGuard Scriptlets, no `ubo-` alias
        case "json-edit", "trusted-json-edit", "json-edit-xhr-response", "trusted-json-edit-xhr-response",
             "json-edit-fetch-response", "trusted-json-edit-fetch-response", "json-edit-fetch-request",
             "jsonl-edit-xhr-response", "trusted-jsonl-edit-xhr-response", "jsonl-edit-fetch-response",
             "trusted-jsonl-edit-fetch-response", "trusted-edit-inbound-object", "trusted-create-html",
             "trusted-prevent-dom-bypass", "trusted-override-element-method", "trusted-prevent-xhr",
             "trusted-prevent-fetch", "edit-object-on-setter", "trusted-edit-outbound-object", "mpegdash-prune":
            return nil   // uBO only
        default:
            return ("ubo-" + name, arguments)
        }
    }

    /// `sites#%#//scriptlet('name', 'arg', …)`, each argument single-quoted and escaped
    /// the way the converter (and `ScriptletCall`) read it back (`\\` and `\'`).
    static func scriptletRule(domains: String, exception: Bool = false, name: String, arguments: [String]) -> String {
        let quoted = ([name] + arguments).map { argument in
            "'" + argument.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
        }
        return "\(domains)\(exception ? "#@%#" : "#%#")//scriptlet(\(quoted.joined(separator: ", ")))"
    }

    // MARK: - HTML filters and :remove-attr() / :remove-class()

    private static func htmlFilter(_ rule: String) -> [String]? {
        let exception: Bool
        let marker: Range<String.Index>
        if let range = rule.range(of: "#@#^") { exception = true; marker = range }
        else if let range = rule.range(of: "##^") { exception = false; marker = range }
        else { return nil }
        let domains = String(rule[..<marker.lowerBound])
        let body = rule[marker.upperBound...]
        let prefix = "script:has-text("
        guard !domains.isEmpty, !domains.contains("/"), body.hasPrefix(prefix), body.hasSuffix(")") else { return [] }
        let text = String(body.dropFirst(prefix.count).dropLast())
        // One :has-text() only; a chain (`:has-text(a):has-text(b)`) would need both to match.
        guard !text.isEmpty, !text.contains("):") else { return [] }
        return [scriptletRule(domains: domains, exception: exception, name: "remove-node-text", arguments: ["script", text])]
    }

    private static let proceduralOperators = [":has-text(", ":upward(", ":xpath(", ":matches-", ":min-text-length(", ":watch-attr(",
                                              ":others(", ":shadow(", ":remove(", ":style(", ":contains(", ":-abp-", ":if("]

    private static func removeOperator(_ rule: String) -> [String]? {
        guard rule.hasSuffix(")"), !rule.contains("#@#"), let marker = rule.range(of: "##") else { return nil }
        let domains = String(rule[..<marker.lowerBound])
        let body = rule[marker.upperBound...]
        for (operation, scriptlet) in [(":remove-attr(", "remove-attr"), (":remove-class(", "remove-class")] {
            guard let range = body.range(of: operation, options: .backwards) else { continue }
            let selector = String(body[..<range.lowerBound])
            let value = String(body[range.upperBound...].dropLast())
            guard !domains.isEmpty, !domains.contains("/"), !selector.isEmpty, !value.isEmpty, !value.hasPrefix("/"),
                  !value.contains(")"), !proceduralOperators.contains(where: { selector.contains($0) }) else { return [] }
            return [scriptletRule(domains: domains, name: scriptlet, arguments: [value, selector])]
        }
        return nil
    }

    // MARK: - Network options

    /// Options the converter parses (`NetworkRule.swift`); a rule with any other one is
    /// left alone, except for the ones rewritten here.
    private static let converterOptions: Set<String> = [
        "all", "third-party", "first-party", "3p", "1p", "match-case", "important", "popup", "badfilter", "domain", "from",
        "method", "elemhide", "ehide", "generichide", "ghide", "genericblock", "specifichide", "shide", "jsinject", "urlblock",
        "content", "document", "doc", "script", "stylesheet", "css", "subdocument", "frame", "image", "xmlhttprequest", "xhr",
        "media", "font", "websocket", "other", "ping",
    ]
    private static let resourceTypes: Set<String> = [
        "script", "stylesheet", "css", "subdocument", "frame", "image", "xmlhttprequest", "xhr", "media", "font", "websocket",
        "other", "ping", "document", "doc", "popup", "all",
    ]
    /// uBO redirect resources that carry nothing: blocking the request is equivalent
    /// enough (the page sees a failed load instead of an empty one).
    private static let emptyResources: Set<String> = [
        "noopjs", "noop.js", "noop.txt", "nooptext", "noop.css", "noopcss", "noop.html", "noopframe", "none", "empty",
        "1x1.gif", "1x1-transparent.gif", "2x2.png", "2x2-transparent.png", "3x2.png", "3x2-transparent.png", "32x32.png",
        "32x32-transparent.png", "noopmp3-0.1s", "noop-0.1s.mp3", "noopmp4-1s", "noop-1s.mp4", "noopvast-2.0", "noopvast-3.0",
        "noopvast-4.0", "noop-vast2.xml", "noop-vast3.xml", "noop-vast4.xml", "noopvmap-1.0", "noop-vmap1.xml",
    ]
    /// uBO redirect resources AdGuard Scriptlets implements as scriptlets (name, arguments).
    private static let stubScriptlets: [String: [(String, [String])]] = [
        "google-ima.js": [("google-ima3", [])], "google-ima3": [("google-ima3", [])],
        "googletagservices_gpt.js": [("googletagservices-gpt", [])], "googletagservices-gpt": [("googletagservices-gpt", [])],
        "googletagservices.com/gpt.js": [("googletagservices-gpt", [])],
        "googlesyndication_adsbygoogle.js": [("googlesyndication-adsbygoogle", [])],
        "googlesyndication-adsbygoogle": [("googlesyndication-adsbygoogle", [])],
        "googlesyndication.com/adsbygoogle.js": [("googlesyndication-adsbygoogle", [])],
        "googletagmanager_gtm.js": [("googletagmanager-gtm", [])], "googletagmanager-gtm": [("googletagmanager-gtm", [])],
        "googletagmanager.com/gtm.js": [("googletagmanager-gtm", [])],
        "google-analytics_analytics.js": [("google-analytics", [])], "google-analytics.com/analytics.js": [("google-analytics", [])],
        "google-analytics_ga.js": [("google-analytics-ga", [])], "google-analytics.com/ga.js": [("google-analytics-ga", [])],
        "amazon_apstag.js": [("amazon-apstag", [])], "amazon-apstag": [("amazon-apstag", [])],
        "scorecardresearch_beacon.js": [("scorecardresearch-beacon", [])],
        "scorecardresearch.com/beacon.js": [("scorecardresearch-beacon", [])],
        "fingerprint2.js": [("fingerprintjs2", [])], "fingerprint3.js": [("fingerprintjs3", [])],
        "fuckadblock.js-3.2.0": [("prevent-fab-3.2.0", [])], "nofab.js": [("prevent-fab-3.2.0", [])],
        "nobab.js": [("prevent-bab", [])],
        "popads.js": [("prevent-popads-net", [])], "popads.net.js": [("prevent-popads-net", [])],
        "prebid-ads.js": [("set-constant", ["canRunAds", "true"]), ("set-constant", ["isAdBlockActive", "false"])],
        "doubleclick_instream_ad_status.js": [("set-constant", ["google_ad_status", "1"])],
        "doubleclick.net/instream/ad_status.js": [("set-constant", ["google_ad_status", "1"])],
    ]

    private static let cosmeticMarkers = ["##", "#@#", "#?#", "#@?#", "#$#", "#@$#", "#%#", "#@%#", "#$?#", "#@$?#", "$$", "$@$"]

    private static func network(_ rule: String) -> [String]? {
        guard !cosmeticMarkers.contains(where: { rule.contains($0) }),
              !(rule.hasPrefix("/") && rule.hasSuffix("/")),
              let dollar = rule.lastIndex(of: "$") else { return nil }
        let pattern = String(rule[..<dollar])
        var tokens = rule[rule.index(after: dollar)...].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        var redirect: (resource: String, onlyIfBlocked: Bool)?
        var denyallow: [String]?
        var sites: String?
        var kept: [String] = []
        var changed = false
        func key(_ token: String) -> String {
            var name = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? token
            if name.hasPrefix("~") { name.removeFirst() }
            return name
        }
        let has: (String) -> Bool = { name in tokens.contains { $0 == name } }
        for token in tokens {
            let name = key(token)
            let value = token.contains("=") ? String(token[token.index(after: token.firstIndex(of: "=")!)...]) : nil
            switch name {
            case "redirect", "redirect-rule":
                guard let value, !value.isEmpty, redirect == nil else { return nil }
                redirect = (String(value.split(separator: ":").first ?? ""), name == "redirect-rule")
                changed = true
            case "denyallow":
                guard let value, !value.isEmpty, denyallow == nil else { return nil }
                denyallow = value.split(separator: "|").map(String.init)
                changed = true
            case "reason":
                changed = true
            case "object":
                // WebKit has no such resource type: `~object` adds nothing, `object` next to
                // other types leaves those.
                if token.hasPrefix("~") || tokens.contains(where: { $0 != token && resourceTypes.contains($0) }) { changed = true }
                else { return nil }
            case "strict3p":
                if has("3p") || has("third-party") { changed = true } else { return nil }
            case "strict1p":
                if has("1p") || has("first-party") { changed = true } else { return nil }
            default:
                guard converterOptions.contains(name), token.range(of: "/") == nil || name == "domain" || name == "from" else { return nil }
                if name == "domain" || name == "from" { sites = value }
                kept.append(token)
            }
        }
        guard changed else { return nil }
        tokens = kept
        let exception = rule.hasPrefix("@@")
        func blockRule() -> String { tokens.isEmpty ? pattern : pattern + "$" + tokens.joined(separator: ",") }
        var output: [String] = []

        if let redirect {
            if exception || denyallow != nil { return nil }
            let positive = sites.map { $0.split(separator: "|").filter { !$0.hasPrefix("~") && !$0.contains("/") } } ?? []
            if emptyResources.contains(redirect.resource) {
                if redirect.onlyIfBlocked { return [] }
                // `*$script,redirect=noopjs` with no pattern would block everything of that type.
                guard !pattern.isEmpty, pattern != "*" || !positive.isEmpty else { return [] }
                return [blockRule()]
            }
            guard let stubs = stubScriptlets[redirect.resource], !positive.isEmpty, let sites,
                  !sites.contains("/") else { return [] }
            let domains = sites.split(separator: "|").joined(separator: ",")
            if !redirect.onlyIfBlocked, !pattern.isEmpty, pattern != "*" { output.append(blockRule()) }
            output += stubs.map { scriptletRule(domains: domains, name: $0.0, arguments: $0.1) }
            return output
        }

        if let denyallow {
            // An exception cannot lift an `$important` block, so such a rule has no equivalent.
            if exception || has("important") || denyallow.contains(where: { $0.contains("/") || $0.contains("*") }) { return [] }
            output.append(blockRule())
            let exceptionOptions = tokens.filter { key($0) != "badfilter" }
            for host in denyallow where !host.isEmpty {
                output.append("@@||\(host)^" + (exceptionOptions.isEmpty ? "" : "$" + exceptionOptions.joined(separator: ",")))
            }
            return output
        }

        // Only `~object` / `reason=` / `strict*` were dropped.
        return [blockRule()]
    }
}
