import UIKit
import WebKit

/// Web Inspector, like the Mac's developer tools (Sources/Kite/Features/DevTools.swift)
/// and Safari's Settings ▸ Advanced ▸ Web Inspector: off until the user turns it on. An
/// inspectable web view can be read and scripted from Safari's Develop menu on a Mac the
/// device is connected to, so by default no tab is. Private tabs follow the same switch,
/// as on the Mac.
@MainActor
enum WebInspector {
    static func install() {
        // The switch itself is in Settings ▸ Advanced (UI/Settings/GeneralSettings.swift).
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { note in
            guard (note.userInfo?["key"] as? String) == "webInspector" else { return }
            MainActor.assumeIsolated { applyToAll() }
        }
    }

    /// A tab's new web view (Tab.install).
    static func apply(to webView: WKWebView) {
        let wanted = Preferences.shared.webInspector
        if webView.isInspectable != wanted { webView.isInspectable = wanted }
    }

    /// The switch changed: every open tab follows at once.
    static func applyToAll() {
        for store in TabLifecycle.shared.allStores {
            for tab in store.allTabs { if let webView = tab.webView { apply(to: webView) } }
        }
    }
}
