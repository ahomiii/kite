import AppKit
import WebKit

/// Brave's hamburger menu, in Brave 1.100's order, keeping only real browser
/// features (no Tor, Leo, Wallet, VPN, Sidebar, Extensions):
/// New tab / New window / New Private Window — Passwords, History ▸,
/// Bookmarks and lists ▸, Downloads, Delete browsing data… — Zoom row —
/// Print…, Find and edit ▸, Save and share ▸, More tools ▸ — Interface switch,
/// Help ▸, Settings.
@MainActor
enum AppMenu {
    static func build(controller: BrowserWindowController) -> NSMenu {
        let menu = NSMenu(title: AppInfo.name)
        menu.autoenablesItems = false
        let app = NSApp.delegate as? AppDelegate
        let tab = controller.model.selectedTab
        let hasPage = tab?.webView != nil

        menu.addItem(ClosureMenuItem("New tab", key: "t", icon: .newTab) { [weak controller] in controller?.newTab(nil) })
        menu.addItem(ClosureMenuItem("New window", key: "n", icon: .window) { app?.newWindow(nil) })
        menu.addItem(ClosureMenuItem("New Private Window", key: "n", modifiers: [.command, .shift], icon: .privateWindowMenu) {
            app?.newPrivateWindow(nil)
        })
        menu.addItem(.separator())

        menu.addItem(ClosureMenuItem("Passwords", icon: .key) { [weak controller] in
            controller?.openInternal("passwords")
        })
        menu.addItem(historyItem(controller))
        menu.addItem(bookmarksItem(controller))
        menu.addItem(ClosureMenuItem("Downloads", key: "l", modifiers: [.command, .option], icon: .download) { [weak controller] in
            controller?.openInternal("downloads")
        })
        if VideoDownloadPrefs.enabled {
            let video = ClosureMenuItem("Download video", icon: .download) { [weak controller] in controller?.downloadVideo() }
            video.isEnabled = VideoSource.webURL(tab?.webView?.url)
            if video.isEnabled { controller.prewarmVideoDownload() }
            menu.addItem(video)
        }
        let agents = submenuItem("AI agents", icon: nil, AgentActivity.menu(controller: controller))
        agents.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        menu.addItem(agents)
        menu.addItem(ClosureMenuItem("Delete browsing data…", key: "\u{8}", modifiers: [.command, .shift], icon: .trash) { [weak controller] in
            controller?.confirmDeleteBrowsingData()
        })
        menu.addItem(.separator())

        let zoom = NSMenuItem()
        zoom.view = ZoomRowView(controller: controller)
        menu.addItem(zoom)
        menu.addItem(.separator())

        let print = ClosureMenuItem("Print…", key: "p", icon: .print) { [weak controller] in controller?.printPage(nil) }
        print.isEnabled = hasPage
        menu.addItem(print)
        menu.addItem(findAndEditItem(controller, enabled: hasPage))
        let share = NSMenu(title: "Save and share")
        share.autoenablesItems = false
        let copy = ClosureMenuItem("Copy link", key: "c", modifiers: [.command, .shift], icon: .link) { [weak controller] in
            controller?.copyURL(nil)
        }
        copy.isEnabled = tab?.url != nil
        share.addItem(copy)
        menu.addItem(submenuItem("Save and share", icon: .share, share))
        menu.addItem(submenuItem("More tools", icon: .tools, moreTools(controller)))
        menu.addItem(.separator())

        let presets = NSMenu(title: "Interface")
        presets.autoenablesItems = false
        for preset in Interface.allCases {
            let entry = ClosureMenuItem(preset.title) { Preferences.shared.interface = preset }
            entry.state = preset == Preferences.shared.interface ? .on : .off
            presets.addItem(entry)
        }
        menu.addItem(submenuItem("Interface", icon: .swap, presets))
        let help = NSMenu(title: "Help")
        help.autoenablesItems = false
        help.addItem(ClosureMenuItem("About \(AppInfo.name)", icon: .infoOutline) {
            NSApp.orderFrontStandardAboutPanel(nil)
        })
        menu.addItem(submenuItem("Help", icon: .help, help))
        menu.addItem(ClosureMenuItem("Settings", key: ",", icon: .settings) { [weak controller] in
            controller?.openSettings()
        })
        FeatureMenus.extendAppMenu(menu, controller: controller)
        return menu
    }

    static func submenuItem(_ title: String, icon: BraveIcons.Name?, _ submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let icon { item.image = BraveIcons.image(icon, size: 16) }
        item.submenu = submenu
        return item
    }

    // MARK: Submenus

    static func historyItem(_ controller: BrowserWindowController) -> NSMenuItem {
        let menu = LazyMenu(title: "History") { [weak controller] menu in
            guard let controller else { return }
            menu.addItem(ClosureMenuItem("History", key: "y", icon: .history) { [weak controller] in
                controller?.openInternal("history")
            })
            let app = NSApp.delegate as? AppDelegate
            let count = app?.lastSessionTabCount ?? 0
            let restore = ClosureMenuItem(count > 0 ? "Restore last session (\(count) \(count == 1 ? "tab" : "tabs"))" : "Restore last session",
                                          icon: .history) { app?.reopenLastSession(nil) }
            restore.isEnabled = count > 0
            menu.addItem(restore)
            menu.addItem(.separator())
            let model = controller.model
            let closed = model.recentlyClosed.prefix(8)
            if !closed.isEmpty {
                let header = NSMenuItem.kiteSectionHeader(title: "Recently closed")
                menu.addItem(header)
                for (index, record) in closed.enumerated() {
                    let item = ClosureMenuItem(record.title.isEmpty ? (record.url == nil ? "New Tab" : displayHost(record.url)) : record.title) { [weak model] in
                        model?.reopenClosedTab(at: index)
                    }
                    item.image = menuFavicon(record.url)
                    if index == 0 { item.keyEquivalent = "t"; item.keyEquivalentModifierMask = [.command, .shift]; Shortcuts.remapHint(item) }
                    menu.addItem(item)
                }
                menu.addItem(.separator())
            }
            if !model.isPrivate {
                let header = NSMenuItem.kiteSectionHeader(title: "Recently visited")
                menu.addItem(header)
                let placeholder = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
                placeholder.isEnabled = false
                menu.addItem(placeholder)
                let box = UncheckedBox((menu, placeholder))
                HistoryStore.shared.list(query: "", limit: 10, offset: 0) { [weak controller] entries in
                    DispatchQueue.main.async { [weak controller] in
                        MainActor.assumeIsolated {
                            let (menu, placeholder) = box.value
                            let index = menu.index(of: placeholder)
                            guard index >= 0 else { return }
                            menu.removeItem(at: index)
                            for (offset, entry) in entries.enumerated() {
                                let item = ClosureMenuItem(entry.title.isEmpty ? displayHost(entry.url) : entry.title) { [weak controller] in
                                    controller?.open(entry.url, newTab: true)
                                }
                                item.image = menuFavicon(entry.url)
                                item.toolTip = entry.url.absoluteString
                                menu.insertItem(item, at: index + offset)
                            }
                            if entries.isEmpty {
                                let none = NSMenuItem(title: "No history yet", action: nil, keyEquivalent: "")
                                none.isEnabled = false
                                menu.insertItem(none, at: index)
                            }
                        }
                    }
                }
            }
        }
        return submenuItem("History", icon: .history, menu)
    }

    static func bookmarksItem(_ controller: BrowserWindowController) -> NSMenuItem {
        let menu = LazyMenu(title: "Bookmarks and lists") { [weak controller] menu in
            guard let controller else { return }
            let tab = controller.model.selectedTab
            let bookmarked = BookmarkStore.shared.isBookmarked(tab?.url)
            let add = ClosureMenuItem(bookmarked ? "Edit bookmark for this tab…" : "Bookmark this tab…", key: "d",
                                      icon: .bookmarkAdd) { [weak controller] in
                guard let controller, let tab = controller.model.selectedTab else { return }
                BookmarkBubble.shared.show(for: tab, controller: controller, anchor: nil)
            }
            add.isEnabled = tab?.url != nil
            menu.addItem(add)
            menu.addItem(ClosureMenuItem("Bookmark all tabs…", key: "d", modifiers: [.command, .shift]) { [weak controller] in
                if let controller { TabContextMenu.bookmarkAllTabs(controller) }
            })
            let bar = ClosureMenuItem("Show bookmarks bar", key: "b", modifiers: [.command, .shift]) {
                Preferences.shared.showBookmarksBar.toggle()
            }
            bar.state = Preferences.shared.showBookmarksBar ? .on : .off
            menu.addItem(bar)
            menu.addItem(ClosureMenuItem("Bookmark manager", key: "b", modifiers: [.command, .option]) { [weak controller] in
                controller?.openInternal("bookmarks")
            })
            menu.addItem(.separator())
            let store = BookmarkStore.shared
            addBookmarks(store.bar.children ?? [], to: menu, controller: controller)
            if let other = store.other.children, !other.isEmpty {
                let other = store.other
                let sub = LazyMenu(title: other.title) { [weak controller] menu in
                    guard let controller else { return }
                    addBookmarks(other.children ?? [], to: menu, controller: controller)
                }
                menu.addItem(submenuItem(other.title, icon: .folder, sub))
            }
        }
        return submenuItem("Bookmarks and lists", icon: .bookmarks, menu)
    }

    /// One level of bookmarks; folders become submenus filled when they open.
    static func addBookmarks(_ nodes: [BookmarkStore.Node], to menu: NSMenu, controller: BrowserWindowController) {
        for node in nodes {
            if node.isFolder {
                let sub = LazyMenu(title: node.title) { [weak controller] sub in
                    guard let controller else { return }
                    addBookmarks(node.children ?? [], to: sub, controller: controller)
                    if sub.items.isEmpty {
                        let empty = NSMenuItem(title: "(empty)", action: nil, keyEquivalent: "")
                        empty.isEnabled = false
                        sub.addItem(empty)
                    }
                }
                menu.addItem(submenuItem(node.title, icon: .folder, sub))
            } else if let url = node.url {
                let item = ClosureMenuItem(node.title) { [weak controller] in controller?.openBookmark(url) }
                item.image = menuFavicon(url)
                item.toolTip = url.absoluteString
                menu.addItem(item)
            }
        }
    }

    static func findAndEditItem(_ controller: BrowserWindowController, enabled: Bool) -> NSMenuItem {
        let menu = NSMenu(title: "Find and edit")
        // Cut/Copy/Paste go through the responder chain (nil target), so they
        // act on the focused text field or web view.
        menu.autoenablesItems = true
        let find = ClosureMenuItem("Find…", key: "f", icon: .search) { [weak controller] in
            controller?.showFindBar(nil)
        }
        menu.addItem(find)
        menu.addItem(.separator())
        for (title, selector, key, icon) in [("Cut", #selector(NSText.cut(_:)), "x", BraveIcons.Name.cut),
                                              ("Copy", #selector(NSText.copy(_:)), "c", .copy),
                                              ("Paste", #selector(NSText.paste(_:)), "v", .paste)] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.image = BraveIcons.image(icon, size: 16)
            menu.addItem(item)
        }
        return submenuItem("Find and edit", icon: .search, menu)
    }

    static func moreTools(_ controller: BrowserWindowController) -> NSMenu {
        let menu = NSMenu(title: "More tools")
        menu.autoenablesItems = false
        if let webView = controller.model.selectedTab?.webView, WebInspector.isAvailable(webView) {
            menu.addItem(ClosureMenuItem("Developer tools", key: "i", modifiers: [.command, .option],
                                         icon: .code) { [weak webView] in
                if let webView { WebInspector.show(webView) }
            })
        }
        return menu
    }

    /// 16 pt menu copies of cached favicons, keyed by the source image (menus
    /// are rebuilt on every open; copying each icon each time was the cost).
    private static let menuIcons = NSMapTable<NSImage, NSImage>.weakToStrongObjects()

    static func menuFavicon(_ url: URL?) -> NSImage? {
        if let icon = FaviconStore.shared.cachedIcon(for: url) {
            if let cached = menuIcons.object(forKey: icon) { return cached }
            guard let copy = icon.copy() as? NSImage else { return icon }
            copy.size = NSSize(width: 16, height: 16)
            menuIcons.setObject(copy, forKey: icon)
            return copy
        }
        return BraveIcons.image(.globe, size: 16)
    }
}

/// Carries main-thread-only objects through a @Sendable hop back to main.
final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// WebKit's inspector (SPI, checked at runtime).
@MainActor
enum WebInspector {
    static func isAvailable(_ webView: WKWebView) -> Bool {
        webView.responds(to: NSSelectorFromString("_inspector"))
    }

    static func show(_ webView: WKWebView) {
        guard DevTools.ensureEnabled() else { return }   // off until the user turns developer tools on
        DevTools.apply(to: webView)
        guard let inspector = webView.perform(NSSelectorFromString("_inspector"))?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: NSSelectorFromString("show")) else { return }
        inspector.perform(NSSelectorFromString("show"))
    }
}

/// Chrome's zoom row: "Zoom   −  100%  +  |  ⛶". Stays open while zooming.
@MainActor
final class ZoomRowView: NSView {
    private weak var controller: BrowserWindowController?
    private let percent = makeLabel("100%", size: 13)

    init(controller: BrowserWindowController) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 290, height: 30))
        autoresizingMask = [.width]
        let icon = makeIcon(.zoomIn, size: 16)
        icon.frame = NSRect(x: 14, y: 7, width: 16, height: 16)
        icon.autoresizingMask = []
        addSubview(icon)
        let title = makeLabel("Zoom", size: 13)
        title.frame = NSRect(x: 38, y: 6, width: 60, height: 17)
        addSubview(title)
        let minus = button(.minus, "Zoom out") { [weak self] in self?.controller?.zoomOut(nil); self?.refresh() }
        let plus = button(.plus, "Zoom in") { [weak self] in self?.controller?.zoomIn(nil); self?.refresh() }
        let full = button(.fullscreen, "Full screen") { [weak self] in
            self?.enclosingMenuItem?.menu?.cancelTracking()
            self?.controller?.window?.toggleFullScreen(nil)
        }
        let separator = SurfaceView(fill: BraveTheme.dividerStrong)
        percent.alignment = .center
        // Right-aligned group.
        for (view, x, w) in [(minus, 162, 28), (percent, 190, 46), (plus, 236, 28)] as [(NSView, CGFloat, CGFloat)] {
            view.frame = NSRect(x: x - 28, y: view === percent ? 6 : 1, width: w, height: view === percent ? 17 : 28)
            view.autoresizingMask = [.minXMargin]
            addSubview(view)
        }
        separator.frame = NSRect(x: 244, y: 4, width: 1, height: 22)
        separator.autoresizingMask = [.minXMargin]
        addSubview(separator)
        full.frame = NSRect(x: 252, y: 1, width: 28, height: 28)
        full.autoresizingMask = [.minXMargin]
        addSubview(full)
        refresh()
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func button(_ icon: BraveIcons.Name, _ label: String, _ action: @escaping () -> Void) -> IconButton {
        let button = IconButton(icon: icon, size: 28, iconSize: 16, label: label)
        button.onClick = action
        button.isEnabled = controller?.model.selectedTab?.webView != nil || icon == .fullscreen
        if !button.isEnabled { button.alphaValue = 0.4 }
        return button
    }

    private func refresh() {
        let zoom = controller?.model.selectedTab?.webView?.pageZoom ?? 1
        percent.stringValue = "\(Int((zoom * 100).rounded()))%"
    }
}
