import Foundation

/// Tab features of round two that need installing: locked private browsing and its setting.
/// (Pinned tabs, tab groups and mute live in the tab model; their menus in `TabMenus`.)
@MainActor
enum TabsFeature {
    static func install() {
        PrivateLock.install()
        PrivateLock.registerSettings()
    }
}
