import AppKit

/// The menu bar, built in code (no nib to load at launch). The same commands
/// exist in every preset (docs/presets.md); every key comes from `Shortcuts` (the
/// registry: Kite's keys per layout and the user's own). Keystrokes reach
/// these items from anywhere: the page (WebKit hands back what the page
/// doesn't use; `MenuKeys.reservedActions` never go to the page), text fields,
/// overlays, and on non-US keyboard layouts (`KeyLayoutFallback`).
/// `-KiteShortcutSelfTest YES` checks every shortcut in every preset.
@MainActor
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()
        let name = AppInfo.name
        typealias C = BrowserWindowController

        main.addItem(submenu("", [
            item("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:))),
            item("Welcome to \(name)…", #selector(AppDelegate.showWelcome(_:))),
            .separator(),
            keyed("settings", item("Settings…", #selector(AppDelegate.showSettings(_:)))),
            keyed("passwords", item("Passwords", #selector(AppDelegate.showPasswords(_:)))),
            .separator(),
            item("Services", nil, submenu: servicesMenu()),
            .separator(),
            keyed("hide", item("Hide \(name)", #selector(NSApplication.hide(_:)))),
            keyed("hideOthers", item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)))),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            // Brave and Arc (Chromium): hold ⌘Q to quit, when turned on (App/QuitConfirmation.swift).
            item("Warn Before Quitting (⌘Q)", #selector(AppDelegate.toggleWarnBeforeQuitting(_:))),
            keyed("quit", item("Quit \(name)", #selector(AppDelegate.quitKite(_:)))),
        ]))

        main.addItem(submenu("File", [
            keyed("newTab", item("New Tab", #selector(C.newTab(_:)))),
            keyed("newWindow", item("New Window", #selector(AppDelegate.newWindow(_:)))),
            keyed("newPrivateWindow", item("New Private Window", #selector(AppDelegate.newPrivateWindow(_:)))),
            keyed("reopenClosedTab", item("Reopen Closed Tab", #selector(C.reopenClosedTab(_:)))),
            keyed("openLocation", item("Open Location…", #selector(C.openLocation(_:)))),
            keyed("openFile", item("Open File…", #selector(C.openFile(_:)))),
            keyed("commandBar", item("Command Bar…", #selector(C.openCommandBar(_:)))),
            .separator(),
            keyed("closeTab", item("Close Tab", #selector(C.closeTab(_:)))),
            keyed("closeOtherTabs", item("Close Other Tabs", #selector(C.closeOtherTabs(_:)))),
            keyed("closeWindow", item("Close Window", #selector(NSWindow.performClose(_:)))),
            .separator(),
            keyed("print", item("Print…", #selector(C.printPage(_:)))),
        ]))

        main.addItem(submenu("Edit", [
            keyed("undo", item("Undo", Selector(("undo:")))),
            keyed("redo", item("Redo", Selector(("redo:")))),
            .separator(),
            keyed("cut", item("Cut", #selector(NSText.cut(_:)))),
            keyed("copy", item("Copy", #selector(NSText.copy(_:)))),
            keyed("paste", item("Paste", #selector(NSText.paste(_:)))),
            keyed("pasteAndMatchStyle", item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)))),
            keyed("selectAll", item("Select All", #selector(NSText.selectAll(_:)))),
            .separator(),
            keyed("copyURL", item("Copy URL", #selector(C.copyURL(_:)))),
            keyed("copyURLMarkdown", item("Copy URL as Markdown", #selector(C.copyURLAsMarkdown(_:)))),
            .separator(),
            keyed("find", item("Find…", #selector(C.showFindBar(_:)))),
            keyed("findNext", item("Find Next", #selector(C.findNextMatch(_:)))),
            keyed("findPrevious", item("Find Previous", #selector(C.findPreviousMatch(_:)))),
            keyed("useSelectionForFind", item("Use Selection for Find", #selector(C.useSelectionForFind(_:)))),
            keyed("jumpToSelection", item("Jump to Selection", #selector(C.jumpToSelection(_:)))),
        ]))

        let interface = NSMenu(title: "Interface")
        interface.items = Interface.allCases.map { preset in
            let entry = item(preset.title, #selector(AppDelegate.switchInterface(_:)))
            entry.representedObject = preset.rawValue
            return entry
        } + [.separator(), keyed("nextLayout", item("Next Interface", #selector(AppDelegate.toggleInterface(_:))))]
        let interfaceItem = NSMenuItem(title: "Interface", action: nil, keyEquivalent: "")
        interfaceItem.submenu = interface

        let viewItems: [NSMenuItem] = [
            interfaceItem,
            keyed("toggleSidebar", item("Toggle Sidebar", #selector(C.toggleSidebar(_:)))),
            keyed("showAllTabs", item("Show All Tabs", #selector(C.showAllTabs(_:)))),
            keyed("bookmarksBar", item("Always Show Bookmarks Bar", #selector(C.toggleBookmarksBar(_:)))),
            .separator(),
            keyed("reload", item("Reload Page", #selector(C.reloadPage(_:)))),
            keyed("hardReload", item("Force Reload", #selector(C.hardReload(_:)))),
            keyed("stop", item("Stop", #selector(C.stopLoading(_:)))),
            .separator(),
            keyed("actualSize", item("Actual Size", #selector(C.actualSize(_:)))),
            keyed("zoomIn", item("Zoom In", #selector(C.zoomIn(_:)))),
            hidden(keyed("zoomIn", item("Zoom In", #selector(C.zoomIn(_:))), alternate: 1)),   // ⌘= works too (no ⇧ needed)
            keyed("zoomOut", item("Zoom Out", #selector(C.zoomOut(_:)))),
            .separator(),
            keyed("fullScreen", item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)))),
        ]
        main.addItem(submenu("View", viewItems))

        let closed = LazyMenu(title: "Recently Closed") { menu in
            guard let controller = Features.frontController else { return }
            let records = controller.model.recentlyClosed.prefix(15)
            if records.isEmpty {
                let none = NSMenuItem(title: "No Recently Closed Tabs", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            for (index, record) in records.enumerated() {
                menu.addItem(ClosureMenuItem(record.title.isEmpty ? (record.url?.absoluteString ?? "Untitled") : record.title) {
                    [weak controller] in controller?.model.reopenClosedTab(at: index)
                })
            }
        }
        let closedItem = NSMenuItem(title: "Recently Closed", action: nil, keyEquivalent: "")
        closedItem.submenu = closed
        main.addItem(submenu("History", [
            keyed("back", item("Back", #selector(C.goBack(_:)))),
            keyed("forward", item("Forward", #selector(C.goForward(_:)))),
            .separator(),
            keyed("history", item("Show Full History", #selector(C.showHistoryPage(_:)))),
            closedItem,
            item("Reopen All Windows from Last Session", #selector(AppDelegate.reopenLastSession(_:))),
            .separator(),
            item("Clear Browsing History", #selector(AppDelegate.clearHistory(_:))),
        ]))

        let bookmarkList = LazyMenu(title: "Bookmarks") { menu in
            let all = BookmarkStore.shared.all().filter { $0.url != nil }.prefix(30)
            for node in all {
                guard let url = node.url else { continue }
                let entry = ClosureMenuItem(node.title.isEmpty ? url.absoluteString : node.title) {
                    Features.frontController?.open(url, newTab: false)
                }
                menu.addItem(entry)
            }
            if all.isEmpty {
                let none = NSMenuItem(title: "No Bookmarks", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
        }
        let bookmarkListItem = NSMenuItem(title: "All Bookmarks", action: nil, keyEquivalent: "")
        bookmarkListItem.submenu = bookmarkList
        main.addItem(submenu("Bookmarks", [
            keyed("bookmark", item("Bookmark This Page", #selector(C.bookmarkPage(_:)))),
            keyed("bookmarkAllTabs", item("Bookmark All Tabs…", #selector(C.bookmarkAllTabs(_:)))),
            keyed("bookmarkManager", item("Bookmark Manager", #selector(C.showBookmarkManager(_:)))),
            keyed("showBookmarks", item("Show Bookmarks", #selector(C.showBookmarksPanel(_:)))),
            .separator(),
            bookmarkListItem,
        ]))

        let groupColors = NSMenu(title: "Color")
        groupColors.items = TabGroupColor.allCases.map { color in
            let entry = item(color.title, #selector(C.setTabGroupColor(_:)))
            entry.representedObject = color.rawValue
            return entry
        }
        let groupColorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        groupColorItem.submenu = groupColors
        let groupItem = submenu("Tab Group", [
            item("Add Tab to New Group", #selector(C.addTabToNewGroup(_:))),
            item("Remove Tab from Group", #selector(C.removeTabFromGroup(_:))),
            .separator(),
            item("Name Group…", #selector(C.nameTabGroup(_:))),
            groupColorItem,
            item("Collapse Group", #selector(C.toggleGroupCollapsed(_:))),
            item("Ungroup", #selector(C.ungroupTabs(_:))),
            item("Close Group", #selector(C.closeTabGroup(_:))),
        ])

        let spaces = LazyMenu(title: "Switch to Space") { menu in
            guard let model = Features.frontController?.model else { return }
            for (index, space) in model.spaces.enumerated() {
                let entry = item(space.name, #selector(C.selectSpaceItem(_:)))
                if index < 9 { Shortcuts.attach(entry, "space\(index + 1)") }
                entry.tag = index
                entry.state = index == model.currentSpaceIndex ? .on : .off
                menu.addItem(entry)
            }
        }
        let spacesItem = NSMenuItem(title: "Switch to Space", action: nil, keyEquivalent: "")
        spacesItem.submenu = spaces
        let moveSpaces = LazyMenu(title: "Move Tab to Space") { menu in
            guard let model = Features.frontController?.model else { return }
            for (index, space) in model.spaces.enumerated() {
                let entry = item(space.name, #selector(C.moveTabToSpaceItem(_:)))
                entry.tag = index
                entry.isEnabled = index != model.currentSpaceIndex && model.selectedTab != nil
                menu.addItem(entry)
            }
        }
        let moveSpacesItem = NSMenuItem(title: "Move Tab to Space", action: nil, keyEquivalent: "")
        moveSpacesItem.submenu = moveSpaces

        var tabItems: [NSMenuItem] = [
            keyed("searchTabs", item("Search Tabs…", #selector(C.showTabSearchPanel(_:)))),
            keyed("recentTabs", item("Show Recent Tabs", #selector(C.showRecentTabs(_:)))),
            .separator(),
            keyed("pinTab", item("Pin Tab", #selector(C.togglePin(_:)))),
            keyed("duplicateTab", item("Duplicate Tab", #selector(C.duplicateTab(_:)))),
            keyed("muteTab", item("Mute Tab", #selector(C.toggleMute(_:)))),
            groupItem,
            .separator(),
            keyed("nextTab", item("Next Tab", #selector(C.nextTab(_:)))),
            keyed("previousTab", item("Previous Tab", #selector(C.previousTab(_:)))),
            hidden(keyed("nextTab", item("Next Tab", #selector(C.nextTab(_:))), alternate: 2)),
            hidden(keyed("previousTab", item("Previous Tab", #selector(C.previousTab(_:))), alternate: 2)),
            hidden(keyed("nextTab", item("Next Tab", #selector(C.nextTab(_:))), alternate: 1)),
            hidden(keyed("previousTab", item("Previous Tab", #selector(C.previousTab(_:))), alternate: 1)),
            // ⌃Page Down / ⌃Page Up (Chrome, Safari).
            hidden(keyed("nextTab", item("Next Tab", #selector(C.nextTab(_:))), alternate: 3)),
            hidden(keyed("previousTab", item("Previous Tab", #selector(C.previousTab(_:))), alternate: 3)),
            .separator(),
            keyed("splitAdd", item("Add Split View", #selector(C.addSplitView(_:)))),
            keyed("splitClose", item("Close Split View", #selector(C.closeSplitView(_:)))),
            // ⌘O while a Peek is open (handleSharedKeyEquivalent); otherwise ⌘O is Open File….
            item("Open Peek as Tab", #selector(C.openPeekInTab(_:))),
            item("Close Peek", #selector(C.closePeekView(_:))),
            .separator(),
            keyed("nextSpace", item("Next Space", #selector(C.nextSpace(_:)))),
            keyed("previousSpace", item("Previous Space", #selector(C.previousSpace(_:)))),
            hidden(keyed("nextSpace", item("Next Space", #selector(C.nextSpace(_:))), alternate: 1)),
            hidden(keyed("previousSpace", item("Previous Space", #selector(C.previousSpace(_:))), alternate: 1)),
            spacesItem,
            moveSpacesItem,
            keyed("newSpace", item("New Space…", #selector(C.newSpace(_:)))),
            item("Rename Space…", #selector(C.renameSpace(_:))),
            item("Delete Space", #selector(C.deleteSpace(_:))),
            keyed("clearUnpinned", item("Clear Unpinned Tabs", #selector(C.clearUnpinnedTabs(_:)))),
            .separator(),
        ]
        for number in 1...9 {
            let entry = keyed("tab\(number)", item(number == 9 ? "Select Last Tab" : "Select Tab \(number)", #selector(C.selectTabNumber(_:))))
            entry.tag = number
            tabItems.append(entry)
        }
        main.addItem(submenu("Tab", tabItems))

        let window = submenu("Window", [
            keyed("minimize", item("Minimize", #selector(NSWindow.performMiniaturize(_:)))),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            keyed("downloads", item("Downloads", #selector(C.showDownloadsPage(_:)))),
            agentsItem(),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        main.addItem(window)
        NSApp.windowsMenu = window.submenu
        main.addItem(submenu("Help", []))
        NSApp.helpMenu = main.items.last?.submenu
        FeatureMenus.install(into: main)
        Shortcuts.apply(main)
        MenuKeys.disableAutomaticLocalization(main)
        return main
    }

    /// Window ▸ AI Agents (built when it opens: check marks follow the settings).
    private static func agentsItem() -> NSMenuItem {
        let menu = LazyMenu(title: "AI Agents") { menu in
            for item in AgentActivity.menu(controller: Features.frontController).items {
                item.menu?.removeItem(item)
                menu.addItem(item)
            }
        }
        let item = NSMenuItem(title: "AI Agents", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// The standard Services menu (Kite ▸ Services).
    private static func servicesMenu() -> NSMenu {
        let menu = NSMenu(title: "Services")
        NSApp.servicesMenu = menu
        return menu
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        menu.items = items
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    static func item(_ title: String, _ action: Selector, _ key: String = "",
                     _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        return item
    }

    private static func item(_ title: String, _ action: Selector?, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// A second key for a listed command: works, not shown.
    private static func hidden(_ item: NSMenuItem) -> NSMenuItem {
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        return item
    }

    /// Gives `item` the keys of shortcut `id` (`Shortcuts.all`); `alternate`: a hidden second key's slot.
    static func keyed(_ id: String, _ item: NSMenuItem, alternate: Int = 0) -> NSMenuItem {
        Shortcuts.attach(item, id, alternate: alternate)
        return item
    }
}
