import WebKit

/// Global Privacy Control (Settings ▸ Privacy, on by default, as in Brave): every request
/// carries `Sec-GPC: 1` and pages read `navigator.globalPrivacyControl === true`, the signal
/// several US states (California's CCPA among them) and EU regulators treat as an opt-out
/// of selling or sharing the user's data.
///
/// macOS 27: `WKWebpagePreferences.globalPrivacyControlEnabled`, set for every navigation
/// (header and property both come from WebKit). Older macOS (14–26): the header from a
/// one-rule content rule list (`modify-headers`, applied once the navigation names it in
/// `_activeContentRuleListActionPatterns`, SPI since macOS 13) and the property from a
/// document-start page script in every frame. A changed setting applies to pages loaded
/// after it (the script part: to tabs opened after it).
@MainActor
enum NavigationPrivacy {
    static var isEnabled: Bool { Preferences.shared.globalPrivacyControl }

    /// The older-macOS path (also forced with `-KiteGPCFallback YES` in debug builds, for its test).
    static let usesFallback: Bool = {
        #if DEBUG
        if LaunchArguments.bool("KiteGPCFallback") { return true }
        #endif
        if #available(macOS 27.0, *) { return false }
        return true
    }()

    static let identifier = "kite-gpc.v1"
    static let headerRules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"modify-headers","priority":1,"request-headers":[{"operation":"set","header":"Sec-GPC","value":"1"}]}}]"#
    static let script = """
    (() => { try { Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get() { return true; }, configurable: true, enumerable: true }); } catch (e) {} })();void 0;
    """

    private static var list: WKContentRuleList?
    private static var waiting: [WeakController] = []
    private static var compiling = false
    private final class WeakController { weak var value: WKUserContentController?; init(_ value: WKUserContentController) { self.value = value } }

    private static let patternsSelector = NSSelectorFromString("_setActiveContentRuleListActionPatterns:")
    private static let patternsGetter = NSSelectorFromString("_activeContentRuleListActionPatterns")

    /// A new tab's controller (WebEngine.configureFresh): on older macOS, the header list and the script.
    static func install(on controller: WKUserContentController) {
        guard isEnabled, usesFallback else { return }
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        if let list { controller.add(list); return }
        waiting.append(WeakController(controller))
        guard !compiling else { return }
        compiling = true
        let folder = AppPaths.support.appendingPathComponent("NavigationPrivacy", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: folder) else { return }
        Task { @MainActor in
            var compiled = try? await store.contentRuleList(forIdentifier: identifier)
            if compiled == nil { compiled = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: headerRules) }
            list = compiled
            if let compiled { for item in waiting { item.value?.add(compiled) } }
            waiting = []
        }
    }

    /// `decidePolicyFor navigationAction`, every frame, before the decision handler.
    static func prepare(_ preferences: WKWebpagePreferences) {
        guard isEnabled else { return }
        if !usesFallback, #available(macOS 27.0, *) {
            preferences.globalPrivacyControlEnabled = true
            return
        }
        guard preferences.responds(to: patternsSelector) else { return }
        let patterns = NSMutableDictionary()
        if preferences.responds(to: patternsGetter),
           let current = preferences.perform(patternsGetter)?.takeUnretainedValue() as? NSDictionary {
            patterns.addEntries(from: current as! [AnyHashable: Any])
        }
        patterns[identifier] = NSSet(array: ["*://*/*"])
        preferences.perform(patternsSelector, with: patterns)
    }

    // MARK: Advanced tracking and fingerprinting protection

    /// Safari's "Advanced Tracking and Fingerprinting Protection" (Settings ▸ Privacy): in private
    /// windows by default, in normal windows when the setting says so, never on a site whose Shields
    /// are off (the same switch fixes a site either breaks). `_networkConnectionIntegrityPolicy`
    /// (SPI, macOS 13.3+) bits, as Safari and WebKit's MiniBrowser set them:
    /// - `1 << 0` baseline: cloaked (CNAME / IP) trackers blocked in the network process,
    ///   cross-site `document.referrer` hidden, tracking parameters hidden from third-party scripts
    ///   after a cross-site navigation, every Script Tracking Privacy category for known
    ///   fingerprinting scripts;
    /// - `1 << 6` fingerprinting: canvas / audio noise (per page and site), `screen` reports the
    ///   available size;
    /// - `1 << 7` enhanced network privacy (the CFNetwork flag Safari sets);
    /// - `1 << 8` link-decoration filtering with Apple's list on main-frame navigations.
    /// The setter replaces the whole option set, so the current value is read and these bits added.
    #if KITE_BENCH
    /// Bench builds: `-KiteBenchAdvancedBits <n>` replaces the bits (to attribute their cost).
    static let advancedBits: UInt = {
        let bits = UserDefaults.standard.integer(forKey: "KiteBenchAdvancedBits")
        return bits > 0 ? UInt(bits) : 1 << 0 | 1 << 6 | 1 << 7 | 1 << 8
    }()
    #else
    static let advancedBits: UInt = 1 << 0 | 1 << 6 | 1 << 7 | 1 << 8
    #endif
    private typealias IntegrityGetter = @convention(c) (AnyObject, Selector) -> UInt
    private typealias IntegritySetter = @convention(c) (AnyObject, Selector, UInt) -> Void
    private static let integrityGetter = NSSelectorFromString("_networkConnectionIntegrityPolicy")
    private static let integritySetter = NSSelectorFromString("_setNetworkConnectionIntegrityPolicy:")
    private static let integrity: (get: IntegrityGetter, set: IntegritySetter)? = {
        guard let get = class_getInstanceMethod(WKWebpagePreferences.self, integrityGetter),
              let set = class_getInstanceMethod(WKWebpagePreferences.self, integritySetter) else { return nil }
        return (unsafeBitCast(method_getImplementation(get), to: IntegrityGetter.self),
                unsafeBitCast(method_getImplementation(set), to: IntegritySetter.self))
    }()
    static var advancedAvailable: Bool { integrity != nil }

    #if DEBUG
    /// Self-test: the option set a navigation's preferences carry.
    static func integrityPolicy(of preferences: WKWebpagePreferences) -> UInt? { integrity.map { $0.get(preferences, integrityGetter) } }
    #endif

    /// Whether a top-level page at `url` gets the protections (web pages only: not Kite's own, not files).
    static func advancedApplies(to url: URL?, isPrivate: Bool) -> Bool {
        guard advancedAvailable, let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        switch Preferences.shared.advancedPrivacy {
        case .off: return false
        case .privateOnly: if !isPrivate { return false }
        case .all: break
        }
        guard let host = url.host, !host.isEmpty else { return true }
        return WebEngine.shared.blocker.isEnabled(for: host, isPrivate: isPrivate)
    }

    /// `decidePolicyFor navigationAction`, every frame, before the decision handler. `topURL`: the
    /// top-level page's (the navigation's own for a main-frame navigation).
    static func prepareAdvanced(_ preferences: WKWebpagePreferences, topURL: URL?, isPrivate: Bool) {
        guard let integrity, advancedApplies(to: topURL, isPrivate: isPrivate) else { return }
        integrity.set(preferences, integritySetter, integrity.get(preferences, integrityGetter) | advancedBits)
    }
}

