import AppKit

/// Commands of the shared features, on the window controller so every preset's
/// menu bar, command bar and shortcuts reach them through the responder chain.
/// See docs/presets.md ("Menu bar") for the full map.
extension BrowserWindowController {
    /// The window's split groups (created on first use).
    var splits: SplitManager {
        if let splitsIfLoaded { return splitsIfLoaded }
        let manager = SplitManager(controller: self)
        splitsIfLoaded = manager
        return manager
    }

    // MARK: Menu actions

    /// ⌘K in every preset (⌘T / ⌘L also open it in Arc).
    @objc func openCommandBar(_ sender: Any?) {
        PageFullscreen.shared.exit(in: window)
        showCommandBar(.newTab)
    }

    /// ⌃⇧=: splits the multi-selected tabs (Arc ⌘-click), else asks for the
    /// page to show beside the current tab.
    @objc func addSplitView(_ sender: Any?) {
        let picked = chrome?.takeTabsForSplit() ?? []
        if picked.count >= 2 { splits.split(Array(picked.prefix(SplitManager.maxPanes))); return }
        guard model.selectedTab != nil, splitsIfLoaded?.canAddPane ?? true else { NSSound.beep(); return }
        showCommandBar(.split)
    }

    /// ⌃⇧−
    @objc func closeSplitView(_ sender: Any?) {
        guard let group = splitsIfLoaded?.visible else { NSSound.beep(); return }
        splits.endSplit(group)
    }

    /// ⌘O while a Peek is open.
    @objc func openPeekInTab(_ sender: Any?) { openPeekAsTab() }
    @objc func closePeekView(_ sender: Any?) { closePeek() }

    /// ⌃Tab (Arc) / ⌃` (tab strips): the recent-tab switcher.
    @objc func showRecentTabs(_ sender: Any?) { handleSwitcherKey(backward: false) }

    /// ⇧⌘K: closes the current space's unpinned tabs (reopen with ⇧⌘T).
    @objc func clearUnpinnedTabs(_ sender: Any?) {
        model.clearTodayTabs()
        if model.allTabs.isEmpty, Preferences.shared.interface.closesWindowWithLastTab { openNewTabPage() }
        else if model.selectedTab == nil, !Preferences.shared.interface.isSidebarStyle { openNewTabPage() }
    }

    // MARK: Spaces

    /// Switch to Space ▸ (tag = index), ⌃1…⌃9.
    @objc func selectSpaceItem(_ sender: NSMenuItem) { switchToSpace(at: sender.tag) }

    /// Move Tab to Space ▸ (tag = index).
    @objc func moveTabToSpaceItem(_ sender: NSMenuItem) {
        guard let tab = model.selectedTab else { return }
        moveTab(tab, toSpaceAt: sender.tag)
    }

    @objc func newSpace(_ sender: Any?) {
        if chrome?.presentSpaceEditor(for: nil) == true { return }
        promptForName(title: "New Space", message: "Name the space. Its tabs are kept apart from your other spaces.",
                      initial: "Space \(model.spaces.count + 1)", button: "Create") { [weak self] name in
            self?.createSpace(named: name)
        }
    }

    @objc func renameSpace(_ sender: Any?) {
        let space = model.currentSpace
        if chrome?.presentSpaceEditor(for: space) == true { return }
        promptForName(title: "Rename Space", message: "", initial: space.name, button: "Rename") { [weak self] name in
            space.name = name
            self?.model.updateSpace(space)
        }
    }

    /// Deletes the current space at once, no sheet: ⌘Z (and the Vertical sidebar's Undo) brings it back.
    @objc func deleteSpace(_ sender: Any?) {
        let space = model.currentSpace
        if let arc = chrome as? ArcChrome {
            arc.deleteSpace(space)
        } else if let index = model.spaces.firstIndex(where: { $0 === space }) {
            model.removeSpace(at: index)
        }
        spaceDidChange()
    }

    func createSpace(named name: String) {
        let icons = ["circle.fill", "star.fill", "briefcase.fill", "house.fill", "book.fill", "leaf.fill", "bolt.fill"]
        model.addSpace(name: name, icon: icons[model.spaces.count % icons.count], color: .next(after: model.spaces))
        spaceDidChange()
    }

    func switchToSpace(at index: Int) {
        guard model.spaces.indices.contains(index) else { return }
        model.selectSpace(at: index)
        spaceDidChange()
    }

    func moveTab(_ tab: Tab, toSpaceAt index: Int) {
        guard model.spaces.indices.contains(index), model.space(of: tab) !== model.spaces[index] || tab.kind != .normal else { return }
        model.move(tab, toSpaceAt: index)
        spaceDidChange()
    }

    /// Tab strips never show an empty window: an empty space gets a New Tab Page.
    func spaceDidChange() {
        guard Preferences.shared.interface.hasTabStrip, model.selectedTab == nil else { return }
        if let tab = model.currentSpace.tabs.first ?? model.currentSpace.pinned.first ?? model.favorites.first {
            model.select(tab)
        } else {
            openNewTabPage()
            tabForEmptyWindow = model.selectedTab
        }
    }

    func promptForName(title: String, message: String, initial: String, button: String,
                               done: @escaping (String) -> Void) {
        guard let window, !AppDelegate.isBackground else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
            MainActor.assumeIsolated { done(name) }
        }
    }

    // MARK: Bookmarks and tab groups

    /// ⌘D in tab-strip presets (Arc: ⌘D pins): bookmarks the page, or removes its bookmark.
    @objc func bookmarkPage(_ sender: Any?) {
        guard let tab = targetTab, let url = tab.url ?? tab.webView?.url else { return }
        if BookmarkStore.shared.isBookmarked(url) { BookmarkStore.shared.remove(url: url) }
        else { BookmarkStore.shared.add(url: url.withoutSignIn, title: tab.displayTitle) }
    }

    @objc func addTabToNewGroup(_ sender: Any?) {
        guard let tab = model.selectedTab else { return }
        _ = model.createGroup(with: [tab])
    }

    @objc func removeTabFromGroup(_ sender: Any?) {
        if let tab = model.selectedTab { model.removeFromGroup(tab) }
    }

    @objc func toggleGroupCollapsed(_ sender: Any?) {
        guard let tab = model.selectedTab, let group = model.group(for: tab) else { return }
        model.setCollapsed(group, !group.isCollapsed)
    }

    @objc func ungroupTabs(_ sender: Any?) {
        guard let tab = model.selectedTab, let group = model.group(for: tab) else { return }
        model.ungroup(group)
    }

    @objc func closeTabGroup(_ sender: Any?) {
        guard let tab = model.selectedTab, let group = model.group(for: tab) else { return }
        model.undoNote("Close Group")
        // A tab outside the group first (Chrome, TabGroupActions.closeGroup): closing the
        // selected member would select the next member, which closes next, and so on,
        // creating and loading a web view for each.
        if let outside = model.nearestTab(outside: group, from: tab) { model.select(outside) }
        for member in model.tabs(in: group) { model.close(member) }
        if model.allTabs.isEmpty { window?.performClose(nil) }
    }

    @objc func nameTabGroup(_ sender: Any?) {
        guard let tab = model.selectedTab, let group = model.group(for: tab) else { return }
        promptForName(title: "Name Group", message: "", initial: group.title, button: "OK") { [weak self] name in
            self?.model.updateGroup(group, title: name)
        }
    }

    /// Tab Group ▸ Color ▸ (representedObject = TabGroupColor raw value).
    @objc func setTabGroupColor(_ sender: NSMenuItem) {
        guard let tab = model.selectedTab, let group = model.group(for: tab),
              let color = (sender.representedObject as? String).flatMap(TabGroupColor.init) else { return }
        model.updateGroup(group, color: color)
    }

    // MARK: Validation

    /// Menu validation for the shared commands (nil: not one of them).
    func validateSharedItem(_ item: NSMenuItem) -> Bool? {
        let interface = Preferences.shared.interface
        let tab = model.selectedTab
        let group = tab.flatMap { model.group(for: $0) }
        switch item.action {
        case #selector(openCommandBar(_:)): return true
        case #selector(addSplitView(_:)):
            return tab != nil && peekView == nil && (splitsIfLoaded?.canAddPane ?? true) && model.allTabs.count > 1
        case #selector(closeSplitView(_:)): return splitsIfLoaded?.visible != nil
        case #selector(openPeekInTab(_:)), #selector(closePeekView(_:)): return peekView != nil
        case #selector(showRecentTabs(_:)): return recentTabs(limit: 2).count > 1
        case #selector(clearUnpinnedTabs(_:)): return !model.currentSpace.tabs.isEmpty
        case #selector(selectSpaceItem(_:)):
            item.state = item.tag == model.currentSpaceIndex ? .on : .off
            return model.spaces.indices.contains(item.tag)
        case #selector(moveTabToSpaceItem(_:)):
            return tab != nil && model.spaces.indices.contains(item.tag) && item.tag != model.currentSpaceIndex
        case #selector(nextSpace(_:)), #selector(previousSpace(_:)): return model.spaces.count > 1
        case #selector(newSpace(_:)): return !model.isPrivate || model.spaces.count < 9
        case #selector(renameSpace(_:)): return true
        case #selector(deleteSpace(_:)): return model.spaces.count > 1
        case #selector(bookmarkPage(_:)):
            let url = targetTab?.url
            item.title = BookmarkStore.shared.isBookmarked(url) ? "Remove Bookmark" : "Bookmark This Page"
            return url.map(BookmarkStore.isAllowed) ?? false
        case #selector(addTabToNewGroup(_:)):
            return interface.showsTabGroups && tab != nil && tab?.kind != .favorite
        case #selector(removeTabFromGroup(_:)), #selector(ungroupTabs(_:)), #selector(closeTabGroup(_:)),
             #selector(nameTabGroup(_:)):
            return interface.showsTabGroups && group != nil
        case #selector(toggleGroupCollapsed(_:)):
            item.title = group?.isCollapsed == true ? "Expand Group" : "Collapse Group"
            return interface.showsTabGroups && group != nil
        case #selector(setTabGroupColor(_:)):
            item.state = group?.color.rawValue == item.representedObject as? String ? .on : .off
            return interface.showsTabGroups && group != nil
        default: return nil
        }
    }

    // MARK: Keys

    /// Shortcuts matched before the menu bar, by the character the key types in
    /// the current layout (⌃⇧= is ⌃+ on US keyboards, ⌃⇧7 → "=" on Hungarian…);
    /// Tab, Esc, Return and Space go by key code (`Shortcuts.typedKey`). The menu shows the same shortcuts.
    func handleSharedKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53, flags.isEmpty, let bar = commandBar, !bar.hasMarkedText {   // Esc closes the command bar before menus or the page see it
            dismissCommandBar()
            return true
        }
        if event.keyCode == 53, flags.isEmpty, peekView != nil {   // Esc closes the Peek before its page sees it
            closePeek()
            return true
        }
        // A ⌃Tab while the switcher is open (its monitor misses keys a self-test routes here).
        if event.keyCode == 48, flags == [.control] || flags == [.control, .shift], tabSwitcher != nil {
            handleSwitcherKey(backward: flags.contains(.shift))
            return true
        }
        // The keys `Shortcuts` marks `handler: true` (the user's or Kite's own, per layout).
        for id in Shortcuts.handlerIDs(for: event) {
            switch id {
            case "recentTabs", "recentTabsBack":                            // ⌃` (Horizontal) / ⌃Tab (Vertical)
                handleSwitcherKey(backward: id == "recentTabsBack")
                return true
            case "splitAdd":                                                // ⌃⇧=
                addSplitView(nil)
                return true
            case "splitClose":                                              // ⌃⇧−
                closeSplitView(nil)
                return true
            case "peekToTab":                                               // ⌘O: Peek → tab
                guard peekView != nil else { continue }
                openPeekAsTab()
                return true
            case let space where space.hasPrefix("space"):                  // ⌃1…⌃9: spaces
                guard let number = Int(space.dropFirst(5)), model.spaces.indices.contains(number - 1) else { continue }
                switchToSpace(at: number - 1)
                return true
            default:
                continue
            }
        }
        return false
    }

    // MARK: Command bar commands

    /// Kite's commands whose title matches `text` (every word, any order).
    func commandSuggestions(matching text: String) -> [Suggestion] {
        let words = text.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty, words.joined().count >= 2 else { return [] }
        var list: [Suggestion] = []
        func add(_ title: String, _ shortcut: @autoclosure () -> String = "", _ action: @escaping @MainActor () -> Void) {
            let lower = title.lowercased()
            guard words.allSatisfy({ lower.contains($0) }) else { return }
            list.append(Suggestion(kind: .command, title: title, subtitle: shortcut(), url: nil, action: action))
        }
        let tab = model.selectedTab
        let interface = Preferences.shared.interface
        add("New Window", Shortcuts.display("newWindow")) { (NSApp.delegate as? AppDelegate)?.newWindow(nil) }
        add("New Private Window", Shortcuts.display("newPrivateWindow")) { (NSApp.delegate as? AppDelegate)?.newPrivateWindow(nil) }
        if !model.recentlyClosed.isEmpty { add("Reopen Closed Tab", Shortcuts.display("reopenClosedTab")) { [weak self] in self?.model.reopenClosedTab() } }
        if let tab {
            add("Close Tab", Shortcuts.display("closeTab")) { [weak self] in self?.closeTab(nil) }
            add("Duplicate Tab") { [weak self] in self?.model.duplicate(tab) }
            add(tab.kind == .normal ? "Pin Tab" : "Unpin Tab", MenuKeys.shortcut(for: #selector(togglePin(_:)))) { [weak self] in
                self?.model.togglePin(tab)
            }
            add(tab.isMuted ? "Unmute Tab" : "Mute Tab") { tab.setMuted(!tab.isMuted) }
            add("Copy URL", MenuKeys.shortcut(for: #selector(copyURL(_:)))) { [weak self] in self?.copyURL(nil) }
            if splitsIfLoaded?.visible != nil {
                add("Close Split View", Shortcuts.display("splitClose")) { [weak self] in self?.closeSplitView(nil) }
            }
            if let group = splitsIfLoaded?.visible {
                for layout in SplitLayout.allCases where layout != .grid || group.count > 2 {
                    add("Split View: \(layout.title)") { [weak self] in self?.splitsIfLoaded?.arrange(group, layout) }
                }
            }
            if splitsIfLoaded?.canAddPane ?? true, model.allTabs.count > 1 {
                add("Add Split View", Shortcuts.display("splitAdd")) { [weak self] in
                    DispatchQueue.main.async { self?.showCommandBar(.split) }
                }
            }
            if ReaderMode.isAvailable(tab) {
                add(ReaderMode.isActive(tab) ? "Exit Reader Mode" : "Reader Mode",
                    MenuKeys.shortcut(for: #selector(FeatureCommands.toggleReaderMode(_:)))) { ReaderMode.toggle(tab) }
            }
            add("Find in Page", Shortcuts.display("find")) { [weak self] in self?.showFindBar(nil) }
            if interface.showsTabGroups {
                if let group = model.group(for: tab) {
                    add(group.isCollapsed ? "Expand Tab Group" : "Collapse Tab Group") { [weak self] in
                        self?.model.setCollapsed(group, !group.isCollapsed)
                    }
                    add("Remove Tab from Group") { [weak self] in self?.model.removeFromGroup(tab) }
                } else if tab.kind != .favorite {
                    add("Add Tab to New Group") { [weak self] in _ = self?.model.createGroup(with: [tab]) }
                }
            }
            if let url = tab.url, BookmarkStore.isAllowed(url) {
                add(BookmarkStore.shared.isBookmarked(url) ? "Remove Bookmark" : "Bookmark This Page",
                    MenuKeys.shortcut(for: #selector(bookmarkPage(_:)))) { [weak self] in self?.bookmarkPage(nil) }
            }
        }
        if !model.currentSpace.tabs.isEmpty { add("Clear Unpinned Tabs", MenuKeys.shortcut(for: #selector(clearUnpinnedTabs(_:)))) { [weak self] in self?.clearUnpinnedTabs(nil) } }
        for (index, space) in model.spaces.enumerated() where index != model.currentSpaceIndex {
            add("Switch to Space: \(space.name)", index < 9 ? Shortcuts.display("space\(index + 1)") : "") { [weak self] in self?.switchToSpace(at: index) }
            if let tab { add("Move Tab to Space: \(space.name)") { [weak self] in self?.moveTab(tab, toSpaceAt: index) } }
        }
        add("New Space…") { [weak self] in self?.newSpace(nil) }
        add("Rename Space…") { [weak self] in self?.renameSpace(nil) }
        // Only Arc has a sidebar and side panel; Brave shows tabs across the top.
        if BraveSidebar.isAvailable {
            add("Show Side Panel") { [weak self] in if let self { BraveSidebar.toggle(controller: self) } }
            add("Toggle Sidebar", MenuKeys.shortcut(for: #selector(toggleSidebar(_:)))) { [weak self] in self?.toggleSidebar(nil) }
        }
        if interface.hasTabStrip {
            add(Preferences.shared.showBookmarksBar ? "Hide Bookmarks Bar" : "Show Bookmarks Bar", Shortcuts.display("bookmarksBar")) {
                Preferences.shared.showBookmarksBar.toggle()
            }
        }
        add("Search Tabs", Shortcuts.display("searchTabs")) { [weak self] in self?.showTabSearchPanel(nil) }
        add("History", Shortcuts.display("history")) { [weak self] in self?.showHistoryPage(nil) }
        add("Downloads", Shortcuts.display("downloads")) { [weak self] in self?.showDownloadsPage(nil) }
        add("Bookmarks", Shortcuts.display("bookmarkManager")) { [weak self] in self?.showBookmarkManager(nil) }
        add("Settings", Shortcuts.display("settings")) { [weak self] in self?.openSettings() }
        add("Task Manager", Shortcuts.display("taskManager")) { TaskManager.shared.show() }
        for command in ImportPrompt.commands() { add(command.title, "", command.action) }
        for preset in Interface.allCases where preset != interface {
            add("Interface: \(preset.title)") { Preferences.shared.interface = preset }
        }
        return list
    }

    // MARK: Auto-unload

    /// Sleeps background tabs idle longer than `sleepTabsAfterMinutes` (freeing
    /// their web process while keeping every tab in place). Only where
    /// `Interface.autoUnloadsTabs` (Vertical). Runs on selection and when the window
    /// becomes key, at most every 10 minutes: no timer.
    func unloadIdleTabsIfNeeded(force: Bool = false) {
        guard Preferences.shared.interface.autoUnloadsTabs, !model.isPrivate else { return }
        let minutes = Preferences.shared.sleepTabsAfterMinutes
        guard minutes > 0 else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastUnloadCheck) > 600 else { return }
        lastUnloadCheck = now
        let limit = now.addingTimeInterval(-Double(minutes) * 60)
        // Idle time counts only while this layout is in use and the tab is open in this
        // run: switching to Vertical, or restoring a session, never unloads at once tabs
        // last viewed long ago (or in the other layout, which doesn't track viewing).
        let since = Preferences.shared.interfaceSince
        let selected = model.selectedTab
        for tab in model.allTabs where tab.isLive && tab !== selected
            && max(tab.lastActive, tab.openedAt, since) < limit
            && tab.idleSeconds >= Double(minutes) * 60   // awake time: a night asleep is not hours unused
            && !model.isAgentTab(tab) && splitsIfLoaded?.group(for: tab) == nil
            && TabLifecycle.shared.protection(of: tab) == .none {   // same rules as the proactive sleep
            tab.discard(automatic: true)
        }
    }
}
