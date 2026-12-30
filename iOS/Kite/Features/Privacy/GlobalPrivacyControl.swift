import WebKit

extension Preferences {
    /// Settings ▸ Send Global Privacy Control (on by default, as on the Mac).
    var globalPrivacyControl: Bool { get { bool(GlobalPrivacyControl.key) } set { set(newValue, for: GlobalPrivacyControl.key) } }
}

/// Global Privacy Control, ported from the Mac (Sources/Kite/Web/NavigationPrivacy.swift):
/// every request carries `Sec-GPC: 1` and pages read `navigator.globalPrivacyControl === true`.
///
/// iOS 27: `WKWebpagePreferences.globalPrivacyControlEnabled` on each navigation (WebKit
/// sends the header and sets the property). iOS 17–26: the header from a one-rule content
/// rule list (`modify-headers`, active once the navigation names it in
/// `_activeContentRuleListActionPatterns`, SPI) and the property from a document-start
/// script in every frame. A changed setting applies to pages loaded after it (the script
/// part: to tabs opened after it).
@MainActor
enum GlobalPrivacyControl {
    static let key = "globalPrivacyControl"
    static var isEnabled: Bool { Preferences.shared.globalPrivacyControl }

    /// The iOS 17–26 path (tests force it on iOS 27 to cover it).
    static var forceFallback = false
    static var usesFallback: Bool {
        if forceFallback { return true }
        if #available(iOS 27.0, *) { return false }
        return true
    }

    static let identifier = "kite-gpc.v1"
    static let headerRules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"modify-headers","priority":1,"request-headers":[{"operation":"set","header":"Sec-GPC","value":"1"}]}}]"#
    static let script = """
    (() => { try { Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get() { return true; }, configurable: true, enumerable: true }); } catch (e) {} })();void 0;
    """

    private static var list: WKContentRuleList?
    /// The header list is compiled (tests wait for it).
    static var fallbackReady: Bool { list != nil }
    private static let waiting = NSHashTable<WKUserContentController>.weakObjects()
    private static var compiling = false
    private static let patternsSelector = NSSelectorFromString("_setActiveContentRuleListActionPatterns:")
    private static let patternsGetter = NSSelectorFromString("_activeContentRuleListActionPatterns")

    static func install() {
        Preferences.shared.defaults.register(defaults: [key: true])
        PageScripts.register { controller, _ in installFallback(on: controller) }
        WebHooks.shared.pagePreferences.append { _, _, preferences in prepare(preferences) }
        // The last of the Privacy switches (ShieldsSettings).
        SettingsRegistry.register(order: SettingsRegistry.Order.privacy + 5) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .toggle(title: "Send Global Privacy Control", symbol: "hand.raised",
                        get: { Preferences.shared.globalPrivacyControl }, set: { Preferences.shared.globalPrivacyControl = $0 }),
            ], joinsPrevious: true)
        }
    }

    /// A tab's new controller (WebEngine.configureFresh): before iOS 27, the script and
    /// the header list (compiled once, off the launch path: at the first web view).
    static func installFallback(on controller: WKUserContentController) {
        guard isEnabled, usesFallback else { return }
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        if let list { controller.add(list); return }
        waiting.add(controller)
        guard !compiling, let store = WKContentRuleListStore.default() else { return }
        compiling = true
        Task { @MainActor in
            var compiled = try? await store.contentRuleList(forIdentifier: identifier)
            if compiled == nil { compiled = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: headerRules) }
            list = compiled
            if let compiled { for controller in waiting.allObjects { controller.add(compiled) } }
            waiting.removeAllObjects()
            compiling = false
        }
    }

    /// Every main-frame navigation's preferences (WebHooks.pagePreferences).
    static func prepare(_ preferences: WKWebpagePreferences) {
        guard isEnabled else { return }
        if !usesFallback, #available(iOS 27.0, *) {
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
}
