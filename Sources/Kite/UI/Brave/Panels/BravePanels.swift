import AppKit

// Contract between the Brave window chrome (Sources/Kite/UI/Brave/*.swift) and
// the Brave panels (Sources/Kite/UI/Brave/Panels/*). The chrome calls these;
// the panels engineer implements them. Signatures are fixed.
//
// Every panel is created lazily on first use and one instance per type is
// reused; nothing runs (no timers, observers or monitors) while it is closed.

@MainActor
enum BravePanels {
    /// Star button / ⌘D: "Bookmark added" bubble (name, folder, Done/Remove) anchored to `anchor`.
    static func showBookmarkBubble(for tab: Tab, controller: BrowserWindowController, anchor: NSView) {
        BookmarkBubble.shared.show(for: tab, controller: controller, anchor: anchor)
    }
    /// Lock / site-info icon in the omnibox clicked.
    static func showSiteInfo(for tab: Tab, controller: BrowserWindowController, anchor: NSView) {
        SiteInfoPanel.shared.show(for: tab, controller: controller, anchor: anchor)
    }
    /// Downloads toolbar button clicked (button only visible when `DownloadManager.shared.items` is non-empty).
    static func showDownloads(controller: BrowserWindowController, anchor: NSView) {
        DownloadsBubble.shared.show(controller: controller, anchor: anchor)
    }
    /// Hamburger (app menu) clicked: Brave's main menu.
    static func appMenu(controller: BrowserWindowController) -> NSMenu {
        AppMenu.build(controller: controller)
    }
    /// Tab search (the chevron at the end of the tab strip, ⌘⇧A).
    static func showTabSearch(controller: BrowserWindowController, anchor: NSView) {
        TabSearchPanel.shared.show(controller: controller, anchor: anchor)
    }
    /// Hover card for a tab in the strip; `anchor` is the tab view. `nil` hides it.
    /// Call on hover enter / exit; the 0.5 s delay, fade and instant retarget are handled here.
    static func showHoverCard(for tab: Tab?, anchor: NSView?) {
        HoverCard.shared.show(tab, anchor: anchor)
    }
    /// Native New Tab Page for an empty tab (also used in private windows).
    static func newTabPage(for tab: Tab, controller: BrowserWindowController) -> NSView? {
        NewTabPages.view(for: tab, controller: controller)
    }
    /// Right-click menu for a tab in the strip.
    static func tabContextMenu(for tab: Tab, controller: BrowserWindowController) -> NSMenu {
        TabContextMenu.build(for: tab, controller: controller)
    }
}
