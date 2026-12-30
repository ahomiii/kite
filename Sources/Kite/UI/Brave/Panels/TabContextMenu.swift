import AppKit

/// Right-click menu of a tab, Brave 1.100 / Chrome order (reading list
/// left out):
/// New Tab to the Right, Add tab to group ▸ / Remove from group, Move tab to
/// new window (another window ▸ with other windows open) — Reload, Duplicate, Pin,
/// Mute Tab, Mute Site — Close, Close Duplicate Tabs, Close Other Tabs, Close
/// Tabs to the Right — Reopen closed tab, Bookmark All Tabs…
@MainActor
enum TabContextMenu {
    static func build(for tab: Tab, controller: BrowserWindowController) -> NSMenu {
        let menu = NSMenu(title: "Tab")
        menu.autoenablesItems = false
        let model = controller.model
        let strip = model.stripTabs
        let index = strip.firstIndex(of: tab) ?? 0
        let isPinned = tab.kind != .normal

        // Every action checks that the tab is still in this window: it may have
        // closed (or moved) while the menu was open.
        menu.addItem(ClosureMenuItem("New Tab to the Right") { [weak model, weak controller] in
            guard let model, model.contains(tab) else { return }
            // A tab opened next to a grouped tab joins its group (BrowserModel.insert).
            let new = model.newTab(url: nil, select: false, after: tab)
            model.select(new)
            controller?.chrome.focusAddressBar()
        })
        for item in TabGroupActions.menuItems(for: tab, controller: controller) { menu.addItem(item) }
        menu.addItem(TabGroupActions.moveToWindowItem(for: tab, controller: controller))
        if let item = splitItem(for: tab, controller: controller) { menu.addItem(item) }
        menu.addItem(.separator())

        menu.addItem(ClosureMenuItem("Reload") { [weak model] in if model?.contains(tab) == true { tab.reload() } })
        menu.addItem(ClosureMenuItem("Duplicate") { [weak model] in
            guard let model, model.contains(tab) else { return }
            model.duplicate(tab)   // the copy joins the tab's group (BrowserModel.insert)
        })
        menu.addItem(ClosureMenuItem(isPinned ? "Unpin" : "Pin") { [weak model] in
            guard let model, model.contains(tab) else { return }
            model.togglePin(tab)
        })
        let mute = ClosureMenuItem(tab.isMuted ? "Unmute Tab" : "Mute Tab") { [weak model] in
            if model?.contains(tab) == true { tab.setMuted(!tab.isMuted) }
        }
        menu.addItem(mute)
        let host = tab.url?.host
        let siteTabs = strip.filter { $0.url?.host == host && host != nil }
        let siteMuted = !siteTabs.isEmpty && siteTabs.allSatisfy(\.isMuted)
        let muteSite = ClosureMenuItem(siteMuted ? "Unmute Site" : "Mute Site") { [weak model] in
            for other in siteTabs where model?.contains(other) == true { other.setMuted(!siteMuted) }
        }
        muteSite.isEnabled = host != nil
        menu.addItem(muteSite)
        menu.addItem(.separator())

        let unload = ClosureMenuItem("Sleep Tab") { [weak model] in
            if let model, model.contains(tab) { model.unload(tab) }
        }
        unload.isEnabled = tab.isLive
        menu.addItem(unload)
        if !model.isAgentTab(tab) {
            menu.addItem(ClosureMenuItem("Archive Tab") { [weak model] in
                if let model, model.contains(tab) { model.archive(tab) }
            })
        }
        menu.addItem(ClosureMenuItem("Close", key: "w") { [weak controller] in close([tab], controller) })
        let duplicates = strip.filter { $0 !== tab && $0.url != nil && $0.url == tab.url }
        let closeDuplicates = ClosureMenuItem("Close Duplicate Tabs") { [weak controller] in close(duplicates, controller, keeping: tab) }
        closeDuplicates.isEnabled = !duplicates.isEmpty
        menu.addItem(closeDuplicates)
        // Like Chrome, "other" and "to the right" never close pinned tabs.
        let others = strip.filter { $0 !== tab && $0.kind == .normal }
        let closeOthers = ClosureMenuItem("Close Other Tabs") { [weak controller] in close(others, controller, keeping: tab) }
        closeOthers.isEnabled = !others.isEmpty
        menu.addItem(closeOthers)
        let right = strip.suffix(from: min(index + 1, strip.count)).filter { $0.kind == .normal }
        let closeRight = ClosureMenuItem("Close Tabs to the Right") { [weak controller] in close(Array(right), controller, keeping: tab) }
        closeRight.isEnabled = !right.isEmpty
        menu.addItem(closeRight)
        menu.addItem(.separator())

        let reopen = ClosureMenuItem("Reopen closed tab", key: "t", modifiers: [.command, .shift]) { [weak model] in
            model?.reopenClosedTab()
        }
        reopen.isEnabled = !model.recentlyClosed.isEmpty
        menu.addItem(reopen)
        menu.addItem(ClosureMenuItem("Bookmark All Tabs…", key: "d", modifiers: [.command, .shift]) { [weak controller] in
            if let controller { bookmarkAllTabs(controller) }
        })
        return menu
    }

    private static func splitItem(for tab: Tab, controller: BrowserWindowController) -> NSMenuItem? {
        let model = controller.model
        guard tab.agentClient == nil, let active = model.selectedTab, active.agentClient == nil else { return nil }
        if let group = controller.splitsIfLoaded?.group(for: tab) {
            let item = NSMenuItem(title: "Arrange Split View", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.addItem(ClosureMenuItem("Swap Tab Positions") { [weak controller] in
                guard let splits = controller?.splitsIfLoaded, splits.group(for: tab) === group else { return }
                splits.reverse(group)
            })
            submenu.addItem(ClosureMenuItem("Unsplit Tabs") { [weak controller] in
                guard let splits = controller?.splitsIfLoaded, splits.group(for: tab) === group else { return }
                splits.endSplit(group)
            })
            submenu.addItem(.separator())
            controller.splits.arrangeItems(for: tab, in: group).forEach(submenu.addItem)
            item.submenu = submenu
            return item
        }
        if let split = controller.splitsIfLoaded?.visible {
            let item = NSMenuItem(title: "Move Tab into Split View", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            if split.count < SplitManager.maxPanes {
                submenu.addItem(ClosureMenuItem("Add as New Pane") { [weak controller] in
                    guard let controller, controller.splitsIfLoaded?.visible === split, model.contains(tab),
                          controller.splits.group(for: tab) == nil else { return }
                    controller.splits.showBeside(tab)
                })
                submenu.addItem(.separator())
            }
            for pane in split.tabs {
                submenu.addItem(ClosureMenuItem("Replace \(pane.displayTitle)") { [weak controller] in
                    guard let controller, controller.splitsIfLoaded?.visible === split, model.contains(tab),
                          controller.splits.group(for: tab) == nil, split.contains(pane) else { return }
                    controller.splits.replace(pane, with: tab)
                })
            }
            item.submenu = submenu
            return item
        }
        return ClosureMenuItem(tab === active ? "Add Tab to New Split View" : "New Split View with Current Tab") { [weak controller] in
            guard let controller, model.selectedTab === active, model.contains(tab),
                  controller.splitsIfLoaded?.group(for: tab) == nil, controller.splitsIfLoaded?.visible == nil else { return }
            if active === tab { controller.showCommandBar(.split) }
            else { controller.splits.makeSplit(active, tab) }
        }
    }

    /// `keeping`: the right-clicked tab, which stays open (Close Other / to the Right /
    /// Duplicates). When the selected tab is among those closing, that tab is selected
    /// first, like Chrome; else each close would select a neighbor that closes next,
    /// creating and loading a web view for every one of them on the way.
    private static func close(_ tabs: [Tab], _ controller: BrowserWindowController?, keeping: Tab? = nil) {
        guard let controller else { return }
        let model = controller.model
        if let keeping, model.contains(keeping), let selected = model.selectedTab, tabs.contains(selected) {
            model.select(keeping)
        }
        for tab in tabs where model.stripTabs.contains(tab) { model.close(tab) }
        // Brave closes the window with its last tab.
        controller.closeIfOutOfTabs()
    }

    /// Chrome's "Bookmark all tabs": asks for a folder name, then saves every tab
    /// of the window into a new folder on the bookmarks bar.
    static func bookmarkAllTabs(_ controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        let tabs = controller.model.stripTabs.filter { $0.url != nil }
        guard !tabs.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Bookmark all tabs"
        alert.informativeText = "Saves the \(tabs.count) open tab\(tabs.count == 1 ? "" : "s") in a new folder on the bookmarks bar."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = "New folder"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let store = BookmarkStore.shared
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            store.addFolder(title: name.isEmpty ? "New folder" : name, to: store.bar)
            guard let folder = store.bar.children?.last, folder.isFolder else { return }
            var children = folder.children ?? []
            for tab in tabs {
                guard let url = tab.url else { continue }
                children.append(BookmarkStore.Node(title: tab.displayTitle, url: url.withoutSignIn))
            }
            // Through rename() so the store re-indexes and saves.
            folder.children = children
            store.rename(folder, title: folder.title, url: nil)
        }
    }
}
