import UIKit

/// Light / dark for the whole app, or follow the system (the Mac's `AppearanceMode`).
enum AppearanceMode: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

extension Preferences {
    var appearance: AppearanceMode {
        get { AppearanceMode(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system }
        set { set(newValue.rawValue, for: "appearance") }
    }
}

/// Settings ▸ Appearance: every window switches at once, with a short cross-fade (none
/// with Reduce Motion). A new window gets it from SceneDelegate.
@MainActor
enum Appearance {
    static func install() {
        // Under Default Browser App, in the first group.
        SettingsRegistry.register(order: SettingsRegistry.Order.general + 5) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .choice(title: "Appearance", symbol: "circle.lefthalf.filled", options: AppearanceMode.allCases.map(\.title),
                        get: { AppearanceMode.allCases.firstIndex(of: Preferences.shared.appearance) ?? 0 },
                        set: { Preferences.shared.appearance = AppearanceMode.allCases[$0] }),
            ], joinsPrevious: true)
        }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { note in
            guard (note.userInfo?["key"] as? String) == "appearance" else { return }
            MainActor.assumeIsolated { applyToAll() }
        }
    }

    static func apply(to window: UIWindow) {
        window.overrideUserInterfaceStyle = Preferences.shared.appearance.style
    }

    static func applyToAll() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows {
            guard window.overrideUserInterfaceStyle != Preferences.shared.appearance.style else { continue }
            if UIAccessibility.isReduceMotionEnabled || window.isHidden {
                apply(to: window)
            } else {
                UIView.transition(with: window, duration: 0.3, options: [.transitionCrossDissolve, .allowUserInteraction]) { apply(to: window) }
            }
        }
    }
}
