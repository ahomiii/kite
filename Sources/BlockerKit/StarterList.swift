import Foundation
import WebKit

/// The ads and trackers that are on most pages, as one small WebKit list that compiles in a
/// fraction of a second: it blocks while the full lists compile for the first time (a new
/// profile, a macOS update that changed WebKit's bytecode), then it goes.
///
/// Why: the full lists need seconds, and the first of them (the plain host list) does not hold
/// these hosts. Each of them has wildcard exceptions, so its blocks live in the wildcard list
/// (`RuleBuilder.wildcardShards`), which compiles last. Until that one was in, a new Kite
/// blocked none of the requests people notice.
///
/// It never blocks what the full lists let through, only less: every block is one of theirs,
/// narrowed to third-party subresources (never a page or a frame), and every exception that
/// could lift it is here, made coarser. The exceptions for single sites are most of what makes
/// the full list slow to compile, so they are merged: a site with any exception for a host
/// gets that whole host lifted.
///
/// Built with the bundled data (`BlockerData.starterRules`), compiled in the app itself.
enum StarterList {
    /// The component name in its identifier (`blockerkit.starter.<hash>`): not a switchable one.
    static let component = "starter"

    /// Registrable (or narrower) hosts of the ad exchanges, ad servers, analytics and social
    /// pixels found on the most sites. A host no list blocks adds nothing.
    static let hosts: [String] = """
        doubleclick.net googlesyndication.com googleadservices.com google-analytics.com googletagmanager.com
        googletagservices.com 2mdn.net app-measurement.com
        facebook.net facebook.com ads-twitter.com ads.linkedin.com licdn.com ads.pinterest.com ct.pinterest.com
        tr.snapchat.com sc-static.net redditstatic.com bat.bing.com clarity.ms
        amazon-adsystem.com criteo.com criteo.net adnxs.com adsrvr.org rubiconproject.com pubmatic.com openx.net
        casalemedia.com indexww.com 3lift.com triplelift.com sharethrough.com smartadserver.com media.net
        contextweb.com bidswitch.net adform.net yieldmo.com gumgum.com teads.tv sovrn.com lijit.com 33across.com
        sonobi.com emxdgt.com onetag-sys.com rlcdn.com id5-sync.com seedtag.com improvedigital.com adtelligent.com
        stackadapt.com tapad.com everesttech.net demdex.net omtrdc.net 2o7.net bluekai.com krxd.net crwdcntrl.net
        agkn.com eyeota.net mathtag.com turn.com zemanta.com adkernel.com adition.com yieldlab.net yieldlove.com
        adscale.de ad-delivery.net btloader.com admanmedia.com gemius.pl adocean.pl adverticum.net
        taboola.com outbrain.com outbrainimg.com revcontent.com mgid.com dianomi.com ligatus.com plista.com ntv.io
        sharethis.com addthis.com
        scorecardresearch.com quantserve.com quantcount.com chartbeat.com chartbeat.net parsely.com imrworldwide.com
        moatads.com adsafeprotected.com doubleverify.com comscore.com hotjar.com hotjar.io mouseflow.com fullstory.com
        crazyegg.com luckyorange.com inspectlet.com mixpanel.com amplitude.com segment.io segment.com
        heapanalytics.com kissmetrics.com matomo.cloud statcounter.com histats.com mc.yandex.ru an.yandex.ru
        top-fwz1.mail.ru nr-data.net newrelic.com branch.io appsflyer.com adjust.com permutive.com permutive.app
        piano.io tinypass.com cxense.com bounceexchange.com bouncex.net optimizely.com liadm.com adroll.com
        perfectaudience.com marinsm.com
        propellerads.com popads.net popcash.net adsterra.com exoclick.com exosrv.com juicyads.com trafficjunky.net
        hilltopads.net onclickads.net adcash.com clickadu.com magsrv.com tsyndicate.com realsrv.com ezoic.net
        ezojs.com mediavine.com adthrive.com buysellads.com carbonads.com carbonads.net infolinks.com vidoomy.com
        primis.tech connatix.com undertone.com spotxchange.com spotx.tv springserve.com tremorhub.com innovid.com
        flashtalking.com unrulymedia.com zedo.com zergnet.com skimresources.com viglink.com
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    /// Everything but `document`: an exception for documents only then has nothing to lift here.
    private static let subresources = ["image", "style-sheet", "script", "font", "media", "raw", "svg-document", "popup",
                                       "ping", "fetch", "websocket", "other", "csp-report"]
    private static let scopes = ["if-domain", "if-frame-url", "if-top-url"]

    /// The starter's rules from the ads component's WebKit lists (`shards`, in their order).
    static func build(_ shards: [Data], hosts: [String] = hosts) throws -> (json: Data, rules: Int) {
        let seeds = Set(hosts)
        func suffixes(_ host: String) -> [String] {
            let labels = host.split(separator: ".")
            return labels.indices.map { labels[$0...].joined(separator: ".") }
        }
        /// The starter hosts a URL on `host` (or below) can be on.
        func touched(by host: String) -> [String] {
            let own = Set(suffixes(host))
            return hosts.filter { own.contains($0) || $0.hasSuffix("." + host) }
        }
        func rule(_ action: String, _ trigger: [String: Any]) -> [String: Any] { ["action": ["type": action], "trigger": trigger] }

        var blocks: [[String: Any]] = [], redirects: [[String: Any]] = [], exceptions: [[String: Any]] = []
        // Merged exceptions: scope (`if-domain` …) → starter host ("" for rules on any host) → its values.
        var merged: [String: [String: Set<String>]] = [:]
        var known = Set<Data>()
        for shard in shards {
            guard let entries = try JSONSerialization.jsonObject(with: shard) as? [[String: Any]] else { throw BlockerError("not a rule list") }
            // An exception only reaches the rules before it in its list: the ones ahead of a host's
            // first block (the `$denyallow` groups' own) have nothing to lift here.
            var blocked = Set<String>()
            for entry in entries {
                guard var trigger = entry["trigger"] as? [String: Any], let action = entry["action"] as? [String: Any],
                      let type = action["type"] as? String, let filter = trigger["url-filter"] as? String else { continue }
                let host = RuleBuilder.shape(of: Array(filter.utf8)).host
                let scope = scopes.first { trigger[$0] != nil }
                if type == "block" {
                    guard let host, scope == nil, suffixes(host).contains(where: seeds.contains),
                          trigger["load-type"] as? [String] != ["first-party"] else { continue }
                    let types = (trigger["resource-type"] as? [String] ?? subresources).filter { $0 != "document" }
                    guard !types.isEmpty else { continue }
                    trigger["resource-type"] = types
                    trigger["load-type"] = ["third-party"]
                    blocks.append(rule("block", trigger))
                    blocked.formUnion(touched(by: host))
                    continue
                }
                guard type == "ignore-previous-rules" || type == "redirect",
                      trigger["load-type"] as? [String] != ["first-party"],
                      trigger["resource-type"] as? [String] != ["document"] else { continue }
                let reached = host.map(touched(by:))
                if type == "redirect" {
                    // `$redirect` stand-ins (not `$removeparam`) come first in every list. Here one for single
                    // sites becomes an exception there.
                    guard (action["redirect"] as? [String: Any])?["extension-path"] != nil, let host, let reached, !reached.isEmpty, scope != nil || suffixes(host).contains(where: seeds.contains) else { continue }
                } else if !(reached?.contains(where: blocked.contains) ?? !blocked.isEmpty) {
                    continue
                }
                if let scope, let values = trigger[scope] as? [String] {
                    for seed in reached ?? [""] { merged[scope, default: [:]][seed, default: []].formUnion(values) }
                } else if known.insert(try JSONSerialization.data(withJSONObject: entry, options: .sortedKeys)).inserted {   // (it is in every list)
                    if type == "redirect" { redirects.append(entry) } else { exceptions.append(entry) }
                }
            }
        }
        for scope in scopes {
            for (host, values) in (merged[scope] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let filter = host.isEmpty ? ".*" : String(decoding: RuleBuilder.hostPrefix, as: UTF8.self)
                    + host.replacingOccurrences(of: ".", with: #"\."#) + "[/:]"
                exceptions.append(rule("ignore-previous-rules", ["url-filter": filter, scope: values.sorted()]))
            }
        }
        let rules = redirects + blocks + exceptions
        return (try JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes]), rules.count)
    }
}
