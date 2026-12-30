import AppKit

/// Commands the Brave menus and shortcuts need, added to the window controller
/// from here so the core file stays untouched. Menu-bar items reach them
/// through the responder chain.
extension BrowserWindowController {
    /// Opens kite://<page>, reusing a tab already showing it, else the current
    /// New Tab Page, else a new tab (Chrome's singleton-tab behavior).
    func openInternal(_ page: String, query: String? = nil) {
        // History, downloads (Settings ▸ Downloads) and passwords live in Settings.
        if page == "history" || page == "passwords" || page == Settings.downloadsSection { openSettings(section: page); return }
        guard let url = URL(string: "\(InternalPages.scheme)://\(page)" + (query.map { "?\($0)" } ?? "")) else { return }
        if let existing = model.stripTabs.first(where: { $0.url?.scheme == InternalPages.scheme && $0.url?.host == page }) {
            model.select(existing)
            if query != nil, existing.url?.query != query { existing.load(url) }
            return
        }
        open(url, newTab: !(model.selectedTab?.isNewTabPage ?? false))
    }

    /// "Delete browsing data…": confirmation sheet, then clears history and caches.
    func confirmDeleteBrowsingData() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete browsing data?"
        alert.informativeText = "This deletes your browsing history and cached images and files."
        alert.addButton(withTitle: "Delete data")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            (NSApp.delegate as? AppDelegate)?.clearHistory(nil)
        }
    }

    /// ⌘⇧A
    @objc func showTabSearchPanel(_ sender: Any?) {
        let sidebar = chrome as? ArcChrome
        let button: NSView? = (chrome as? BraveChrome)?.toolbar.searchTabs ?? sidebar?.sidebar.searchTabs
        TabSearchPanel.shared.show(controller: self, anchor: sidebar?.sidebarHidden == true ? nil : button)
    }

    /// ⌘Y
    @objc func showHistoryPage(_ sender: Any?) { openInternal("history") }
    /// ⌥⌘L: Settings ▸ Downloads
    @objc func showDownloadsPage(_ sender: Any?) { openInternal("downloads") }
    /// ⌥⌘B
    @objc func showBookmarkManager(_ sender: Any?) { openInternal("bookmarks") }
}
