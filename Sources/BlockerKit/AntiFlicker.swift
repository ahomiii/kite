import Foundation

/// Anti-flicker snippets: A/B-testing tools tell sites to hide the page until their library has
/// applied the experiment (Adobe Target's `body{opacity:0!important}` for up to 3 s, VWO's for its
/// `settings_tolerance`, Kameleoon's `* { visibility: hidden }`, Google Optimize's `async-hide`
/// for up to 4 s). When Kite blocks that library, or the request that decides the experiment, the
/// page stays blank until the snippet's timeout. `ContentBlocker` then removes the snippet's hiding
/// at once (`InjectionBuilder.unhideScript`, BlockerKit's content world).
///
/// Exact and free elsewhere: it runs only after Kite blocked one of these vendors' requests on the
/// page (WebKit's per-request callback), only removes that vendor's own hiding, and pages without such
/// a request get no script at all. Nothing is loaded: the blocked request stays blocked.
enum AntiFlicker {
    struct Vendor: Sendable {
        let name: String
        /// Request hosts (and every host below them).
        let hosts: [String]
        /// Last path components of the vendor's library when sites host it themselves (`/at.js`).
        let files: [String]
        /// `id`s of the `<style>` elements the snippet adds.
        let styles: [String]
        /// Classes the snippet puts on `<html>`.
        let rootClasses: [String]
        /// Paths on its hosts that do not decide the experiment (measurement beacons, sent after it applied).
        var beacons: [String] = []
    }

    static let vendors: [Vendor] = [
        // at.js / mbox.js prehiding snippet (`at-body-style`), decisions from `<client>.tt.omtrdc.net`.
        Vendor(name: "Adobe Target", hosts: ["tt.omtrdc.net"], files: ["at.js", "at.min.js", "mbox.js"],
               styles: ["at-body-style"], rootClasses: []),
        // Adobe Experience Platform Web SDK (alloy.js) prehiding snippet; its Edge Network. (The bundled lists
        // block only its `collect` beacons; AdGuard's CNAME list, a setting, blocks the whole edge.)
        Vendor(name: "Adobe Web SDK", hosts: ["edge.adobedc.net", "adobedc.demdex.net"], files: ["alloy.js", "alloy.min.js"],
               styles: ["alloy-prehiding"], rootClasses: [], beacons: ["/collect"]),
        // VWO SmartCode (uBlock lifts the block of its loader; EasyPrivacy still blocks its library, `/cdn/edrv/`).
        Vendor(name: "VWO", hosts: ["visualwebsiteoptimizer.com", "vwo.com"], files: [],
               styles: ["_vis_opt_path_hides"], rootClasses: [],
               beacons: ["/collect/", "/track-", "ping_tpc", "/apm", "/v.gif", "/ee.gif"]),
        Vendor(name: "Kameleoon", hosts: ["kameleoon.com", "kameleoon.eu", "kameleoon.io"], files: ["kameleoon.js", "kameleoon.min.js"],
               styles: ["kameleoonLoadingStyleSheet"], rootClasses: []),
        // Google Optimize's snippet (the product is gone; the snippet is still on many sites).
        Vendor(name: "Google Optimize", hosts: ["googleoptimize.com", "googleoptimize-cn.com"], files: [],
               styles: [], rootClasses: ["async-hide"]),
    ]

    /// The vendor a blocked request belongs to; nil for any other request (the common case: a few
    /// string comparisons).
    static func vendor(for url: URL) -> Vendor? {
        guard let host = url.host?.lowercased() else { return nil }
        let file = url.lastPathComponent.lowercased()
        for vendor in vendors {
            if vendor.hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                let path = url.path.lowercased()
                return vendor.beacons.contains(where: { path.contains($0) }) ? nil : vendor
            }
            if !file.isEmpty, vendor.files.contains(file) { return vendor }
        }
        return nil
    }
}
