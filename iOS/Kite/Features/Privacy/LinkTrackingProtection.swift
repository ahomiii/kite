import WebKit

/// Link Tracking Protection (Safari's, in Advanced Tracking and Fingerprinting
/// Protection): known click-ID and campaign parameters (`utm_*`, `fbclid`, `gclid`,
/// `mc_eid`, …) are removed from the address of a top-level navigation the user starts
/// (a link, a typed / pasted / shared URL) before it loads, so the destination can't tie
/// the visit to an ad click or an e-mail. Sites' own JavaScript navigations and server
/// redirects are left alone (they may depend on their parameters). Setting: off, in
/// private tabs, everywhere (default, like Safari 26).
enum LinkTrackingProtection {
    enum Mode: Int, CaseIterable {
        case off = 0, privateBrowsing = 1, allBrowsing = 2

        var title: String {
            switch self {
            case .off: "Off"
            case .privateBrowsing: "Private Browsing"
            case .allBrowsing: "All Browsing"
            }
        }
    }

    static let preferenceKey = "linkTrackingProtection"

    /// Exact parameter names (compared lowercased). Click IDs and e-mail / campaign
    /// identifiers from Brave's and Firefox's query-stripping lists.
    static let parameters: Set<String> = [
        // Ad click IDs
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid",
        "li_fat_id", "epik", "igshid", "igsh", "srsltid", "rb_clickid", "s_cid", "wickedid", "_kx",
        // E-mail marketing (Mailchimp, HubSpot, Marketo, Vero, Oracle Eloqua, Blueshift, …)
        "mc_eid", "mc_cid", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsctatracking",
        "vero_conv", "vero_id", "oly_anon_id", "oly_enc_id", "_openstat", "ml_subscriber", "ml_subscriber_hash",
        "bsft_clkid", "bsft_eid", "bsft_mid", "bsft_uid", "ss_email_id", "elqtrackid", "elqtrack",
        "oft_id", "oft_k", "oft_lk", "oft_d", "oft_c", "oft_ck", "oft_ids", "oft_sk", "oft_cp",
        "__s", "guce_referrer", "guce_referrer_sig", "sc_cid", "ndclid", "sccid",
        // From Brave's list (2026-12, as the Mac's BlockerKit QueryFilter): Google's cross-domain linker
        // (carries the Analytics client id), Branch, Adobe, Salesforce Marketing Cloud, Facebook, Impact,
        // Matomo, Yandex and others
        "_gl", "_bhlid", "_branch_match_id", "_branch_referrer", "at_recipient_id", "at_recipient_list", "bbeml",
        "et_rid", "fb_action_ids", "fb_comment_id", "irclickid", "mtm_cid", "pk_cid", "sc_customer", "sc_eh",
        "sc_uid", "sfmc_activityid", "sfmc_id", "sms_click", "sms_source", "sms_uph", "syclid", "unicorn_click_id",
        "vgo_ee", "ymclid", "ysclid",
    ]

    /// Removed everywhere but on an unsubscribe or "view this e-mail" page, which reads them to
    /// know whose subscription it is: without them an unsubscribe link from an e-mail fails
    /// (Brave keeps them there too, `kConditionalQueryStringTrackers`; the Mac's QueryFilter).
    static let unsubscribeParameters: Set<String> = ["mkt_tok", "ck_subscriber_id"]
    /// Parts of an address (any case) that mark such a page.
    static let unsubscribeMarks = ["unsubscribe", "emailwebview"]

    /// Parameter name prefixes (lowercased): Google Analytics campaign tags.
    static let prefixes = ["utm_"]

    /// `onUnsubscribePage`: the address is an unsubscribe or e-mail view page (`unsubscribeMarks`).
    static func isTrackingParameter(_ name: String, onUnsubscribePage: Bool = false) -> Bool {
        let name = name.lowercased()
        if unsubscribeParameters.contains(name) { return !onUnsubscribePage }
        return parameters.contains(name) || prefixes.contains { name.hasPrefix($0) && name.count > $0.count }
    }

    /// `url` without its tracking parameters, or nil when it has none. Everything else
    /// (the other parameters, their order and encoding, the fragment) stays as it was.
    static func cleaned(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.percentEncodedQuery, !query.isEmpty else { return nil }
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        let address = url.absoluteString.lowercased()
        let unsubscribe = unsubscribeMarks.contains { address.contains($0) }
        let kept = items.filter { item in
            let rawName = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let name = String(rawName).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawName)
            return !isTrackingParameter(name, onUnsubscribePage: unsubscribe)
        }
        guard kept.count != items.count else { return nil }
        components.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return components.url
    }

    @MainActor
    static var mode: Mode {
        get { Mode(rawValue: Preferences.shared.defaults.integer(forKey: preferenceKey)) ?? .allBrowsing }
        set { Preferences.shared.set(newValue.rawValue, for: preferenceKey) }
    }

    @MainActor
    static func applies(isPrivate: Bool) -> Bool {
        switch mode {
        case .off: false
        case .privateBrowsing: isPrivate
        case .allBrowsing: true
        }
    }

    /// The request to load instead of `action` (its URL cleaned), or nil to let it go.
    /// Only main-frame GET link activations (a link the user follows, also into a new
    /// tab); not redirects, reloads, back/forward, forms or a page's own script
    /// navigations. URLs the app loads (typed, pasted, shared) go through `cleanedUserURL`.
    @MainActor
    static func rewrite(_ action: WKNavigationAction, isPrivate: Bool) -> URLRequest? {
        guard applies(isPrivate: isPrivate), action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? true,
              (action.request.httpMethod ?? "GET").uppercased() == "GET", !isRedirect(action),
              let url = action.request.url, let cleaned = cleaned(url) else { return nil }
        var request = action.request
        request.url = cleaned
        return request
    }

    /// A URL the app is about to load (`Tab.load`: typed, pasted, opened from another app,
    /// a bookmark), cleaned; nil to load it as it is.
    @MainActor
    static func cleanedUserURL(_ url: URL, isPrivate: Bool) -> URL? {
        guard applies(isPrivate: isPrivate) else { return nil }
        return cleaned(url)
    }

    /// `-[WKNavigationAction _isRedirect]` (SPI); false when WebKit doesn't have it.
    @MainActor
    private static func isRedirect(_ action: WKNavigationAction) -> Bool {
        guard action.responds(to: NSSelectorFromString("_isRedirect")) else { return false }
        return (action.value(forKey: "_isRedirect") as? Bool) ?? false
    }
}
