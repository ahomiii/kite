import Foundation
import WebKit

/// Tracking parameters removed from links (Brave's "query filter"): click and campaign
/// identifiers (`fbclid`, `gclid`, `msclkid`, `utm_*`, e-mail marketing ids …) leave the URL
/// of a top-level navigation before the request is sent, so the destination cannot tie the
/// visit to an ad click, a newsletter or a social post.
///
/// A small WebKit list of `redirect` rules (`query-transform.remove-parameters`), compiled at
/// first use. As in Brave, only for navigations that cross sites (the page that started it,
/// if any, is on another registrable domain; also for each server redirect): a site's own
/// links keep their parameters, which some sites need. `ContentBlocker.prepare(_:for:in:)`
/// names this list in the navigation's action patterns only then. Part of the blocker: off
/// where the per-site switch is off; a setting of its own (`stripsTrackingParameters`).
enum QueryFilter {
    /// Exact names, spelled as sites send them: WebKit finds the rule without regard to case but then removes only a
    /// parameter whose name matches exactly (HubSpot sends `hsCtaTracking`; the lowercase name removed nothing).
    /// Brave's query filter, Firefox's query stripping and AdGuard's URL tracking list agree on these.
    static let parameters: [String] = [
        // Ad click ids
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid", "li_fat_id",
        "epik", "igshid", "igsh", "srsltid", "rb_clickid", "s_cid", "wickedid", "_kx", "ndclid", "sccid",
        // E-mail and marketing automation (Mailchimp, HubSpot, Marketo, Vero, Eloqua, Blueshift, Omeda, …)
        "mc_eid", "mc_cid", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsCtaTracking", "hsctatracking", "vero_conv",
        "vero_id", "oly_anon_id", "oly_enc_id", "_openstat", "ml_subscriber", "ml_subscriber_hash", "bsft_clkid",
        "bsft_eid", "bsft_mid", "bsft_uid", "ss_email_id", "elqtrackid", "elqtrack", "oft_id",
        "oft_k", "oft_lk", "oft_d", "oft_c", "oft_ck", "oft_ids", "oft_sk", "oft_cp", "__s", "sc_cid",
        // From Brave's list (2026-12): Google's cross-domain linker (carries the Analytics client id), Branch,
        // Adobe, Salesforce Marketing Cloud, Facebook, Yahoo, Impact, Matomo, Yandex and others
        "_gl", "_bhlid", "_branch_match_id", "_branch_referrer", "at_recipient_id", "at_recipient_list", "bbeml",
        "et_rid", "fb_action_ids", "fb_comment_id", "guce_referrer", "guce_referrer_sig", "irclickid", "mtm_cid",
        "pk_cid", "sc_customer", "sc_eh", "sc_uid", "sfmc_activityid", "sfmc_id", "sms_click", "sms_source",
        "sms_uph", "syclid", "unicorn_click_id", "vgo_ee", "ymclid", "ysclid",
    ]

    /// Removed everywhere but on an unsubscribe or "view this e-mail" page, which reads them to know whose
    /// subscription it is: without them an unsubscribe link opened from webmail fails (Brave keeps them there too,
    /// `kConditionalQueryStringTrackers`).
    static let unsubscribeParameters: [String] = ["mkt_tok", "ck_subscriber_id"]
    /// Parts of an address (any case) that mark such a page.
    static let unsubscribeMarks: [String] = ["unsubscribe", "emailwebview"]

    /// Google Analytics campaign tags (`utm_*`): one rule, these names.
    static let campaignParameters: [String] = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id", "utm_name", "utm_cid",
        "utm_reader", "utm_referrer", "utm_social", "utm_social-type", "utm_brand", "utm_place", "utm_pubreferrer",
        "utm_swu", "utm_viz_id", "utm_int", "utm_keyword", "utm_creative_format", "utm_marketing_tactic",
        "utm_source_platform", "utm_campaign_id", "utm_adgroup", "utm_ad", "utm_placement", "utm_device",
    ]

    /// One rule per parameter (`[?&]name`: a fixed pattern), top-frame documents only.
    static var rules: String {
        func rule(_ filter: String, _ names: [String]) -> String {
            let escaped = NSRegularExpression.escapedPattern(for: filter).replacingOccurrences(of: "\\", with: "\\\\")
            let list = names.map { "\"\($0)\"" }.joined(separator: ",")
            return #"{"trigger":{"url-filter":"[?&]\#(escaped)","resource-type":["document"],"load-context":["top-frame"]},"#
                + #""action":{"type":"redirect","redirect":{"transform":{"query-transform":{"remove-parameters":[\#(list)]}}}}}"#
        }
        // In a list, a later `ignore-previous-rules` rule that matches undoes the rules before it: the two
        // unsubscribe parameters come first, then that rule for unsubscribe pages, then everything else.
        let keep = unsubscribeMarks.map {
            #"{"trigger":{"url-filter":"\#($0)","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"ignore-previous-rules"}}"#
        }
        return "[" + (unsubscribeParameters.map { rule($0 + "=", [$0]) } + keep
                      + parameters.map { rule($0 + "=", [$0]) } + [rule("utm_", campaignParameters)]).joined(separator: ",") + "]"
    }

    /// `blockerkit-query.<hash>`: outside `NativeRuleLists`' prefix, so its pruning leaves it alone.
    static var identifier: String {
        "blockerkit-query." + DataCodec.sha256(Data(rules.utf8)).prefix(16)
    }

    /// The compiled list (looked up, or compiled once into `store`); older versions are removed.
    @MainActor
    static func load(storeURL: URL) async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore(url: storeURL) else { return nil }
        let identifier = identifier
        if let found = try? await store.contentRuleList(forIdentifier: identifier) { return found }
        do {
            let list = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules)
            for old in await store.availableIdentifiers() ?? [] where old.hasPrefix("blockerkit-query.") && old != identifier {
                try? await store.removeContentRuleList(forIdentifier: old)
            }
            return list
        } catch {
            blockerLog.error("Tracking-parameter list did not compile: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Whether a navigation to `url` started by a frame of `source` (nil: the browser, e.g. a typed
    /// or opened link) crosses sites: then its tracking parameters go.
    static func crossesSites(to url: URL?, from source: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return false }
        guard let sourceHost = source?.host?.lowercased(), !sourceHost.isEmpty else { return true }
        return SiteKey.registrableDomain(sourceHost) != SiteKey.registrableDomain(host)
    }
}
