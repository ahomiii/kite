import Foundation

// Foundation-only on purpose: `scripts/blocker-build-data.sh` compiles this file
// into its packing tool, and the updater uses it at run time.

/// A WebKit content rule that can decide whether a new window may open: block
/// rules whose `resource-type` includes `popup` or `document` (ClamBlock's
/// converter emits `$popup` as `["document", "popup"]`), and the
/// `ignore-previous-rules` exceptions after them in the same list. Order matters
/// exactly as in WebKit: an exception cancels earlier matches only.
struct PopupRule: Codable, Sendable, Equatable {
    var block: Bool
    var filter: String
    var caseSensitive: Bool?
    var ifDomain: [String]?
    var unlessDomain: [String]?
    var ifTopURL: [String]?
    var unlessTopURL: [String]?
    var loadType: [String]?
}

enum PopupRuleExtraction {
    private struct Entry: Decodable {
        struct Trigger: Decodable {
            let urlFilter: String
            let caseSensitive: Bool?
            let resourceType: [String]?
            let loadType: [String]?
            let loadContext: [String]?
            let ifDomain: [String]?
            let unlessDomain: [String]?
            let ifTopURL: [String]?
            let unlessTopURL: [String]?
            let ifFrameURL: [String]?
            enum CodingKeys: String, CodingKey {
                case urlFilter = "url-filter", caseSensitive = "url-filter-is-case-sensitive"
                case resourceType = "resource-type", loadType = "load-type", loadContext = "load-context"
                case ifDomain = "if-domain", unlessDomain = "unless-domain"
                case ifTopURL = "if-top-url", unlessTopURL = "unless-top-url", ifFrameURL = "if-frame-url"
            }
        }
        struct Action: Decodable { let type: String }
        let trigger: Trigger
        let action: Action
    }

    /// Extracts the popup-relevant rules, in order, from a WebKit content rule list JSON.
    static func extract(fromRuleListJSON data: Data) throws -> [PopupRule] {
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var rules: [PopupRule] = []
        var seenBlock = false
        for entry in entries {
            let trigger = entry.trigger
            let types = trigger.resourceType
            // A new window's load is a top-frame document (WebKit) / popup (Safari) load.
            if let context = trigger.loadContext, !context.contains("top-frame") { continue }
            if trigger.ifFrameURL != nil { continue }
            switch entry.action.type {
            case "block":
                guard let types, types.contains("popup") || types.contains("document") else { continue }
                seenBlock = true
            case "ignore-previous-rules":
                guard seenBlock else { continue }
                if let types, !types.contains("popup"), !types.contains("document") { continue }
            default:
                continue
            }
            rules.append(PopupRule(block: entry.action.type == "block", filter: trigger.urlFilter,
                                   caseSensitive: trigger.caseSensitive, ifDomain: trigger.ifDomain,
                                   unlessDomain: trigger.unlessDomain, ifTopURL: trigger.ifTopURL,
                                   unlessTopURL: trigger.unlessTopURL, loadType: trigger.loadType))
        }
        // Trailing exceptions after the last block rule still matter; leading ones do not.
        return rules
    }

    /// Every rule of a list as a `PopupRule` (`block: true`), for lists whose rules
    /// all mean the same thing, e.g. the generic-hiding exceptions (`GenericCosmetics`).
    /// Rules scoped by `if-frame-url` or a non-top-frame `load-context` are skipped.
    static func all(fromRuleListJSON data: Data) throws -> [PopupRule] {
        try JSONDecoder().decode([Entry].self, from: data).compactMap { entry in
            let trigger = entry.trigger
            if trigger.ifFrameURL != nil { return nil }
            if let context = trigger.loadContext, !context.contains("top-frame") { return nil }
            return PopupRule(block: true, filter: trigger.urlFilter, caseSensitive: trigger.caseSensitive,
                             ifDomain: trigger.ifDomain, unlessDomain: trigger.unlessDomain,
                             ifTopURL: trigger.ifTopURL, unlessTopURL: trigger.unlessTopURL, loadType: trigger.loadType)
        }
    }

    static func encode(_ rules: [PopupRule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(rules)
    }
}
