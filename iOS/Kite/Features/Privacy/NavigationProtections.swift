import WebKit

extension Preferences {
    /// Settings ▸ Use HTTPS When Available (on by default, as on the Mac): `HTTPSFirst`, the Mac's file.
    var httpsFirst: Bool { get { bool(NavigationProtections.httpsFirstKey) } set { set(newValue, for: NavigationProtections.httpsFirstKey) } }

    /// Settings ▸ Advanced Tracking Protection: private tabs by default (Safari's and the Mac's default).
    var advancedPrivacy: AdvancedTrackingProtection.Mode {
        get { AdvancedTrackingProtection.Mode(rawValue: defaults.integer(forKey: AdvancedTrackingProtection.key)) ?? .privateBrowsing }
        set { set(newValue.rawValue, for: AdvancedTrackingProtection.key) }
    }
}

/// HTTPS-First and Safari's advanced tracking and fingerprinting protection: per-navigation
/// `WKWebpagePreferences` switches (TabWebDelegate), no page script, no rule list, no process.
/// Details and measurements: docs/privacy-protections.md (its iOS section).
@MainActor
enum NavigationProtections {
    static let httpsFirstKey = "httpsFirst"

    static func install() {
        Preferences.shared.defaults.register(defaults: [
            httpsFirstKey: true,
            AdvancedTrackingProtection.key: AdvancedTrackingProtection.Mode.privateBrowsing.rawValue,
        ])
        // In the Privacy group, after Link Tracking Protection (ShieldsSettings), before Global Privacy Control.
        SettingsRegistry.register(order: SettingsRegistry.Order.privacy + 3) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .choice(title: "Advanced Tracking Protection", symbol: "eye.trianglebadge.exclamationmark",
                        options: AdvancedTrackingProtection.Mode.allCases.map(\.title),
                        get: { Preferences.shared.advancedPrivacy.rawValue },
                        set: { Preferences.shared.advancedPrivacy = AdvancedTrackingProtection.Mode(rawValue: $0) ?? .privateBrowsing }),
                .toggle(title: "Use HTTPS When Available", symbol: "lock",
                        get: { Preferences.shared.httpsFirst }, set: { Preferences.shared.httpsFirst = $0 }),
            ], keywords: ["Fingerprinting", "HTTPS", "Secure Connection"], joinsPrevious: true)
        }
    }
}

/// Safari's "Advanced Tracking and Fingerprinting Protection", ported from the Mac
/// (`NavigationPrivacy.prepareAdvanced`, Sources/Kite/Web/NavigationPrivacy.swift): in private
/// tabs by default, in every tab when the setting says so, never on a site whose ad blocker is
/// off (the switch people use for a broken site fixes this too). `_networkConnectionIntegrityPolicy`
/// (SPI, iOS 16.4+) bits, as Safari and WebKit's MiniBrowser set them:
/// - `1 << 0` baseline: cloaked (CNAME / IP) trackers blocked in the network process, cross-site
///   `document.referrer` hidden, tracking parameters hidden from third-party scripts after a
///   cross-site navigation, Script Tracking Privacy for known fingerprinting scripts;
/// - `1 << 6` fingerprinting: canvas / audio noise, `screen` reports the available size;
/// - `1 << 7` enhanced network privacy;
/// - `1 << 8` link-decoration filtering with Apple's list on main-frame navigations.
/// The setter replaces the whole option set, so the current value is read and these bits added.
@MainActor
enum AdvancedTrackingProtection {
    static let key = "advancedPrivacy"

    /// The same three choices as Link Tracking Protection (and Safari's).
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

    static let bits: UInt = 1 << 0 | 1 << 6 | 1 << 7 | 1 << 8

    private typealias IntegrityGetter = @convention(c) (AnyObject, Selector) -> UInt
    private typealias IntegritySetter = @convention(c) (AnyObject, Selector, UInt) -> Void
    private static let getter = NSSelectorFromString("_networkConnectionIntegrityPolicy")
    private static let setter = NSSelectorFromString("_setNetworkConnectionIntegrityPolicy:")
    private static let integrity: (get: IntegrityGetter, set: IntegritySetter)? = {
        guard let get = class_getInstanceMethod(WKWebpagePreferences.self, getter),
              let set = class_getInstanceMethod(WKWebpagePreferences.self, setter) else { return nil }
        return (unsafeBitCast(method_getImplementation(get), to: IntegrityGetter.self),
                unsafeBitCast(method_getImplementation(set), to: IntegritySetter.self))
    }()
    /// This WebKit has the SPI (without it nothing is set).
    static var isAvailable: Bool { integrity != nil }

    /// The option set a navigation's preferences carry (tests).
    static func policy(of preferences: WKWebpagePreferences) -> UInt? { integrity.map { $0.get(preferences, getter) } }

    /// Whether a top-level page at `url` gets the protections (web pages only: not files, not data: pages).
    static func applies(to url: URL?, isPrivate: Bool) -> Bool {
        guard isAvailable, let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        switch Preferences.shared.advancedPrivacy {
        case .off: return false
        case .privateBrowsing: if !isPrivate { return false }
        case .allBrowsing: break
        }
        guard let host = url.host, !host.isEmpty else { return true }
        return WebEngine.shared.blocker.isEnabled(for: host, isPrivate: isPrivate)
    }

    /// `decidePolicyFor navigationAction`, every frame, before the decision handler. `topURL`: the
    /// top-level page's (the navigation's own for a main-frame navigation). One bit OR when it applies.
    static func prepare(_ preferences: WKWebpagePreferences, topURL: URL?, isPrivate: Bool) {
        guard let integrity, applies(to: topURL, isPrivate: isPrivate) else { return }
        integrity.set(preferences, setter, integrity.get(preferences, getter) | bits)
    }
}
