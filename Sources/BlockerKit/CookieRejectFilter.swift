import Foundation

/// What Kite takes from uBlock Origin's cookie-notice list ("uBlock filters – Cookie Notices",
/// part of Brave's default "Cookie notice blocker"): only the rules that **refuse** consent.
///
/// About a third of that list's button-clicking rules press "accept" / "agree" (Brave's lower
/// banner count comes largely from those: research/fable-gap §6.2), and many of its
/// cookie-setting rules store an "accept all" choice. Kite never consents on the user's behalf,
/// so a rule is kept only when it is clearly a refusal:
///
/// - `trusted-click-element`: every selector it clicks (`a, b` clicks a, then b) names a reject /
///   decline / necessary-only control or a neutral step on the way there (settings, save), the
///   last one a refusal, and nothing in it reads as accept / agree / allow / OK / continue.
///   Sourcepoint's choice 13 (reject all) counts, 11 (accept all) and 12 (settings) do not.
///   `:not(…)` is ignored when reading the selector (`button[class*="consent"]:not([class*="reject"])`
///   is an accept button). uBlock-only selector forms (`when-visible:`, `xpath:`) are left out.
/// - `(trusted-)set-cookie`, `(trusted-)set-local-storage-item`: the stored value is a refusal:
///   `deny` / `rejected` / `necessary` …, or a set of choices where everything that is not
///   essential (necessary, required, functional, security …) is false / 0 / denied; or the name is
///   an opt-out (`opt_out`, `…Reject…`) set to something. Consent strings, ids and anything else
///   are left out; so are rules with uBlock's named options (`domain`, `reload`) or `$…$` values,
///   whose arguments AdGuard's scriptlets read differently.
/// - Everything else in the list (hiding rules, other scriptlets) is left out: hiding comes from
///   EasyList Cookie, as before. `site>>` (uBlock: the frames below the site, where consent
///   dialogs often live) stays: `UblockSyntax` stores it for the ancestor lookup of those frames.
///
/// Measured on the 27 Nov 2026 list: 2,409 rules, ~560 kept (≈270 clicks, ≈290 stored choices).
enum CookieRejectFilter {
    /// The rule as Kite keeps it, or nil to leave it out.
    static func keep(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("!") else { return nil }
        // Preprocessor lines stay (`!#if` is handled before this), scriptlet exceptions only disable.
        guard let marker = trimmed.range(of: "##+js(") ?? trimmed.range(of: "#@#+js("), trimmed.hasSuffix(")") else { return nil }
        let exception = trimmed[marker].hasPrefix("#@#")
        let domains = String(trimmed[..<marker.lowerBound])
        let body = String(trimmed[marker.upperBound..<trimmed.index(before: trimmed.endIndex)])
        let rule = domains + (exception ? "#@#+js(" : "##+js(") + body + ")"
        if exception { return rule }
        var arguments = UblockSyntax.splitArguments(body)
        while let last = arguments.last, last.isEmpty, arguments.count > 1 { arguments.removeLast() }
        guard let name = arguments.first else { return nil }
        let rest = Array(arguments.dropFirst())
        switch name {
        case "trusted-click-element":
            return isRefusalClick(rest) ? rule : nil
        case "trusted-set-cookie", "set-cookie", "trusted-set-local-storage-item", "set-local-storage-item":
            guard rest.count >= 2, rest.count <= 3, !rest[1].contains("$") else { return nil }   // name, value[, expiry]
            return isRefusalValue(name: rest[0], value: rest[1]) ? rule : nil
        default:
            return nil
        }
    }

    // MARK: - Clicks

    private static let refusal = try! NSRegularExpression(pattern: """
        reject|decline|deny|denied|refus|disagree|necessary|essential|nécessaire|necessari|notwendig|erforderlich|ablehn|rifiut\
        |rechaz|weiger|afwijz|odrzu|odmítn|avvis|afvis|hylkää|only[- _]?required|required[- _]?only|non[- _]?merci\
        |continue[- _]?without|sans[- _]?accepter|without[- _]?accept|sp_choice_type_13|sp_choice_type_REJECT|truste-consent-required\
        |opt-?out|opt_out|nie zgadzam
        """, options: [.caseInsensitive])
    private static let consent = try! NSRegularExpression(pattern: """
        accept|agree|allow|akzept|zustimm|einverst|einwillig|accetta|acepta|akkoord|akcept|souhlas|godk|hyväksy|tillåt|tillad\
        |zgadzam|sp_choice_type_11|sp_choice_type_ACCEPT|got[- _]?it|\\bok\\b|okay|continue|weiter|fortfahren|zulassen\
        |optin|opt-in|s-rall-bn|c-p-bn|enable[- _]?all|select[- _]?all|consent[- _]?all|i[- _]?understand|approve[- _]?all
        """, options: [.caseInsensitive])
    private static let neutral = try! NSRegularExpression(pattern: """
        setting|manage|option|preference|custom|einstellung|paramètr|personali|details|more|save|speicher|enregistrer\
        |confirm|bestätig|close|schlie|fermer|chiudi|sp_choice_type_12
        """, options: [.caseInsensitive])

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// `:not(…)` removed (its contents say what the element is not).
    private static func withoutNegations(_ selector: String) -> String {
        var out = ""
        var index = selector.startIndex
        while index < selector.endIndex {
            if selector[index...].hasPrefix(":not(") {
                var depth = 0
                var end = index
                while end < selector.endIndex {
                    if selector[end] == "(" { depth += 1 } else if selector[end] == ")" { depth -= 1; if depth == 0 { break } }
                    end = selector.index(after: end)
                }
                index = end < selector.endIndex ? selector.index(after: end) : end
                continue
            }
            out.append(selector[index])
            index = selector.index(after: index)
        }
        return out
    }

    /// Splits uBO's click list at commas outside brackets, parentheses and quotes.
    private static func steps(_ selectors: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for character in selectors {
            if let open = quote { if character == open { quote = nil } }
            else if character == "\"" || character == "'" { quote = character }
            else if character == "[" || character == "(" { depth += 1 }
            else if character == "]" || character == ")" { depth -= 1 }
            else if character == ",", depth == 0 {
                parts.append(current.trimmingCharacters(in: .whitespaces)); current = ""; continue
            }
            current.append(character)
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts.filter { !$0.isEmpty }
    }

    static func isRefusalClick(_ arguments: [String]) -> Bool {
        guard let selectors = arguments.first, !selectors.isEmpty,
              !selectors.contains("when-visible:"), !selectors.hasPrefix("xpath:"), !selectors.contains("xpath(") else { return false }
        // The optional condition must be one AdGuard's scriptlet understands (cookie / localStorage), or none.
        if arguments.count > 1, !arguments[1].isEmpty,
           !arguments[1].hasPrefix("cookie:"), !arguments[1].hasPrefix("!cookie:"),
           !arguments[1].hasPrefix("localStorage:"), !arguments[1].hasPrefix("!localStorage:") { return false }
        let clicks = steps(selectors).map(withoutNegations)
        guard let last = clicks.last, !clicks.contains(where: { matches(consent, $0) }), matches(refusal, last) else { return false }
        return clicks.allSatisfy { matches(refusal, $0) || matches(neutral, $0) }
    }

    // MARK: - Stored choices

    private static let essential = try! NSRegularExpression(pattern: """
        necessary|essential|required|functional|technical|security|strict|mandatory|notwendig|erforderlich|basic|session|functionality\
        |timestamp|stamp|date|version|method|updated|choice
        """, options: [.caseInsensitive])
    private static let refusalValues: Set<String> = [
        "deny", "denied", "reject", "rejected", "declined", "decline", "necessary", "essential", "required", "refused", "opt-out",
        "optout", "minimal", "basic", "functional", "technical", "operational", "essentials", "necessaryonly", "required_only",
        "onlynecessary", "only_necessary", "necessary_only",
    ]
    private static let off: Set<String> = ["false", "0", "denied", "no", "n", "off", "deny", "rejected"]
    private static let pair = try! NSRegularExpression(pattern: #""?([A-Za-z_][A-Za-z0-9_\-.]*)"?\s*[:=]\s*"?([A-Za-z0-9_]+)"?"#)

    static func isRefusalValue(name: String, value raw: String) -> Bool {
        let value = (raw.removingPercentEncoding ?? raw).trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
        let lowered = value.lowercased()
        let key = name.lowercased()
        if key.range(of: #"opt_?out|reject|deny|decline|refus"#, options: .regularExpression) != nil {
            return !value.isEmpty && !["0", "false", "no"].contains(lowered)
        }
        if key.range(of: "accept|agree|allow", options: .regularExpression) != nil, ["false", "0", "no", "n"].contains(lowered) { return true }
        if refusalValues.contains(lowered) { return true }
        // A set of choices: every one that is not essential is off.
        let found = pair.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap { match -> (String, String)? in
            guard let k = Range(match.range(at: 1), in: value), let v = Range(match.range(at: 2), in: value) else { return nil }
            return (String(value[k]), String(value[v]).lowercased())
        }
        guard found.count >= 2 else { return false }
        let optional = found.filter { !matches(essential, $0.0) }
        return !optional.isEmpty && optional.allSatisfy { off.contains($0.1) }
    }
}
