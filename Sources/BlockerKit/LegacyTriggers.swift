import Foundation

/// macOS 13 Ventura. Kite's lists are converted for Safari 26's content blockers, whose
/// triggers may carry `if-frame-url`, `unless-frame-url` and `request-method`. Ventura's
/// WebKit (Safari 18 at most) has none of the three, so before a list compiles there,
/// those rules are rewritten the way the converter writes them for an older Safari
/// (`createLegacyDomainTrigger`): a frame-URL pattern of a domain becomes `if-domain` /
/// `unless-domain` (`*domain`, and `name.*` the converter's 100 popular TLDs), and a rule
/// limited to a request method is left out (the converter has no older form of `$method`
/// either). A rule whose patterns are not plain domains (a `$domain=/regex/`) is left out
/// too. The fields come with Safari 26's WebKit, not with a macOS version: macOS 14 and 15
/// with Safari 17 / 18 lack them as well (an older WebKit ignores a trigger field it does not
/// know, so an exception limited to one frame's site would apply everywhere). macOS 26 and
/// later, and older ones updated to Safari 26, never take this path: their lists compile as they are.
public enum LegacyTriggers {
    /// The converter's `BlockerEntryFactory.POPULAR_TLDS`, which it puts in place of `.*`.
    static let popularTLDs = [
        "com.bd", "com.np", "com", "net", "org", "co", "de", "ru", "fr", "me",
        "it", "nl", "io", "cc", "in", "pl", "xyz", "es", "se", "co.uk",
        "tv", "pro", "info", "site", "us", "online", "ch", "at", "eu", "top",
        "be", "cz", "biz", "fi", "one", "dk", "app", "ca", "to", "vip",
        "com.br", "no", "fun", "live", "mx", "ro", "ws", "pt", "club", "sk",
        "store", "com.au", "jp", "cloud", "hu", "gr", "my", "cl", "ie", "com.tr",
        "cn", "mobi", "life", "com.mx", "dev", "icu", "asia", "com.co", "si", "co.za",
        "shop", "uk", "lt", "lv", "space", "ee", "is", "id", "com.ua", "kz",
        "work", "co.in", "tech", "co.kr", "com.ar", "blog", "pw", "co.il", "ph", "su",
        "co.nz", "rs", "ai", "website", "bg", "ua", "ma", "world", "pe", "link",
    ]

    /// True where the system WebKit is older than Safari 26's (macOS 13, and macOS 14 / 15
    /// without Safari 26), which lacks those trigger fields. Read once: it is part of every
    /// list identifier (`ActiveRules.nativeIdentifier`), so a Safari update compiles the
    /// lists again in their full form.
    public static let needed: Bool = {
        if #available(macOS 26, *) { return false }
        // Unknown version: the older form, which every WebKit compiles.
        guard let version = webKitVersion else { return true }
        return version < firstFrameURLWebKit
    }()

    /// Safari 26.0's WebKit is 622.1 (Safari 18.x: 619–621).
    static let firstFrameURLWebKit = 622

    /// The system WebKit's version without its OS prefix (`CFBundleVersion` `20622.1.22.11.15` → 622).
    static var webKitVersion: Int? {
        let bundle = Bundle(identifier: "com.apple.WebKit") ?? Bundle(path: "/System/Library/Frameworks/WebKit.framework")
        guard let string = bundle?.infoDictionary?["CFBundleVersion"] as? String,
              let major = string.split(separator: ".").first.flatMap({ Int($0) }), major > 0 else { return nil }
        return major % 1000
    }

    private static let keys = ["\"if-frame-url\"", "\"unless-frame-url\"", "\"request-method\""].map { Data($0.utf8) }
    private static let prefix = #"^[^:]+://+([^:/]+\.)?"#
    private static let plainSuffix = #"([/:?#].*)?$"#
    private static let wildcardSuffix = #"\.[^/:]+([/:?#].*)?$"#

    /// The list with every Safari 26-only rule rewritten or left out; the other rules
    /// keep their exact bytes. Returns the input when there is nothing to change.
    public static func rewrite(_ json: Data) throws -> (json: Data, rewritten: Int, dropped: Int) {
        guard keys.contains(where: { json.range(of: $0) != nil }) else { return (json, 0, 0) }
        let entries = try RuleBuilder.splitEntries(json)
        var output = Data("[".utf8)
        output.reserveCapacity(json.count + json.count / 8)
        var first = true
        var rewritten = 0, dropped = 0
        func append(_ bytes: Data) {
            if !first { output.append(UInt8(ascii: ",")) }
            output.append(bytes)
            first = false
        }
        for range in entries {
            let entry = json[range]
            guard keys.contains(where: { entry.range(of: $0) != nil }) else {
                append(entry)
                continue
            }
            if let legacy = legacyEntry(Data(entry)) {
                append(legacy)
                rewritten += 1
            } else {
                dropped += 1
            }
        }
        output.append(UInt8(ascii: "]"))
        return (output, rewritten, dropped)
    }

    /// One rule in its older form, or nil when it has none.
    static func legacyEntry(_ entry: Data) -> Data? {
        guard var rule = (try? JSONSerialization.jsonObject(with: entry)) as? [String: Any],
              var trigger = rule["trigger"] as? [String: Any] else { return nil }
        if trigger["request-method"] != nil { return nil }
        let hasDomainField = trigger["if-domain"] != nil || trigger["unless-domain"] != nil
            || trigger["if-top-url"] != nil || trigger["unless-top-url"] != nil
        for (frameKey, domainKey) in [("if-frame-url", "if-domain"), ("unless-frame-url", "unless-domain")] {
            guard let patterns = trigger[frameKey] else { continue }
            guard !hasDomainField, let patterns = patterns as? [String],
                  let domains = domains(patterns), !domains.isEmpty else { return nil }
            trigger[frameKey] = nil
            trigger[domainKey] = domains
        }
        if trigger["if-domain"] != nil && trigger["unless-domain"] != nil { return nil }
        rule["trigger"] = trigger
        return try? JSONSerialization.data(withJSONObject: rule, options: [.withoutEscapingSlashes])
    }

    /// `if-domain` values for the converter's frame-URL patterns, or nil if one is not a
    /// plain domain (`example\.com`) or a TLD wildcard (`example\.[^/:]+`).
    static func domains(_ patterns: [String]) -> [String]? {
        var result: [String] = []
        for pattern in patterns {
            guard pattern.hasPrefix(prefix) else { return nil }
            var body = pattern.dropFirst(prefix.count)
            let wildcard: Bool
            if body.hasSuffix(wildcardSuffix) {
                body = body.dropLast(wildcardSuffix.count)
                wildcard = true
            } else if body.hasSuffix(plainSuffix) {
                body = body.dropLast(plainSuffix.count)
                wildcard = false
            } else {
                return nil
            }
            let domain = body.replacingOccurrences(of: #"\."#, with: ".")
            guard !domain.isEmpty, domain.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }),
                  !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
            let lower = domain.lowercased()
            if wildcard {
                result.append(contentsOf: popularTLDs.map { "*\(lower).\($0)" })
            } else {
                result.append("*\(lower)")
            }
        }
        return result
    }
}
