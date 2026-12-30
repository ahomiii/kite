import AppKit

// The Vertical sidebar's right-click menus in Ardia's layout and order (ardia-ui
// `popovers/menu_items.rs`: `tab_menu_full`, `multi_tab_menu`, `group_menu_with`), on Kite's own
// actions. Kite's extras (favorites, pinned folders, spaces, archive, split layouts) sit in the
// matching Ardia section. Every action checks that its tab or group is still in this window: it
// may have closed or moved while the menu was open.

extension ArcChrome {
    // MARK: Tab

    func contextMenu(for tab: Tab) -> NSMenu {
        let picked = multiSelectedTabs()
        if picked.count >= 2, picked.contains(tab) { return multiTabMenu(picked) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func guarded(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command],
                     _ action: @escaping (ArcChrome) -> Void) -> ArcMenuItem {
            ArcMenuItem(title, key: key, modifiers: modifiers) { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                action(self)
            }
        }
        // Ardia shows a command's shortcut only on the tab it would act on (the active one).
        let active = tab === model.selectedTab
        func hint(_ key: String) -> String { active ? key : "" }
        let space = model.space(of: tab) ?? model.currentSpace
        let isPinnedish = tab.kind != .normal

        // Copy, duplicate, split, sound.
        var quick: [NSMenuItem] = Self.copyItems([tab], titles: ("Copy Link", "Copy Link as Markdown"),
                                                 hint: active) { [weak self] tabs, markdown in
            self?.copyLinks(tabs, markdown: markdown)
        }
        quick.append(guarded("Duplicate") { $0.model.duplicate(tab) })
        quick += splitItems(for: tab)
        if tab.url != nil {
            quick.append(guarded(tab.isMuted ? "Unmute Tab" : "Mute Tab") { _ in tab.setMuted(!tab.isMuted) })
            if let item = muteSiteItem(for: tab) { quick.append(item) }
        }

        // Where the tab lives.
        var places: [NSMenuItem] = []
        switch tab.kind {
        case .normal:
            places.append(guarded("Pin Tab", key: hint("d")) { $0.model.move(tab, to: .pinned, index: .max) })
        case .pinned:
            places.append(guarded("Unpin", key: hint("d")) { $0.model.move(tab, to: .tabs, index: 0) })
        case .favorite:
            places.append(guarded("Remove from Favorites") { $0.model.move(tab, to: .tabs, index: 0) })
        }
        if isPinnedish, let home = tab.homeURL, let url = tab.url, !url.arcSamePage(as: home) {
            places.append(guarded("Reset Pinned Tab") { tab.resetToHome(); $0.select(tab) })
        }
        places.append(moveToItem(for: tab, in: space))
        if let items = bookmarkItem(for: tab, active: active) { places += items }

        // Customize and sleep.
        var last: [NSMenuItem] = [customizeItem(for: tab)]
        let sleep = guarded("Sleep Tab") { $0.model.unload(tab) }
        sleep.isEnabled = tab.isLive
        last.append(sleep)
        let others = space.tabs.filter { $0 !== tab && $0.kind == .normal }
        let otherSleepers = (space.tabs + space.pinned + model.favorites).filter { $0 !== tab && $0.isLive }
        let sleepOthers = ArcMenuItem("Sleep Other Tabs") { [weak self] in self?.sleep(otherSleepers) }
        sleepOthers.isEnabled = !otherSleepers.isEmpty
        last.append(sleepOthers)
        if !model.isAgentTab(tab) {
            last.append(guarded("Archive Tab") { $0.model.archive(tab) })
        }

        // Closing.
        var closing: [NSMenuItem] = []
        if tab.kind == .normal {
            closing.append(guarded("Close Tab", key: hint("w")) { $0.close(tab) })
            let list = space.tabs
            let index = list.firstIndex(of: tab) ?? 0
            let sub = NSMenu()
            sub.autoenablesItems = false
            func closeItem(_ title: String, _ tabs: [Tab]) -> ArcMenuItem {
                let item = ArcMenuItem(title) { [weak self] in self?.close(tabs, keeping: tab) }
                item.isEnabled = !tabs.isEmpty
                return item
            }
            sub.addItem(closeItem("Close Other Tabs", others))
            sub.addItem(closeItem("Close Tabs Below", Array(list.suffix(from: min(index + 1, list.count)))))
            sub.addItem(closeItem("Close Tabs Above", Array(list.prefix(index))))
            if let split = controller.splitsIfLoaded?.group(for: tab) {
                sub.addItem(.separator())
                sub.addItem(ArcMenuItem("Close Split View") { [weak self] in
                    guard let self else { return }
                    for pane in split.tabs where self.model.contains(pane) { self.close(pane) }
                })
            }
            let item = NSMenuItem(title: "Close Tabs", action: nil, keyEquivalent: "")
            item.submenu = sub
            closing.append(item)
        }

        Self.addSections([quick, places, last, closing], to: menu)
        return menu
    }

    /// Ardia's `multi_tab_menu`: two or more selected tabs.
    private func multiTabMenu(_ picked: [Tab]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let n = picked.count
        func run(_ title: String, _ action: @escaping (ArcChrome, [Tab]) -> Void) -> ArcMenuItem {
            ArcMenuItem(title) { [weak self] in
                guard let self else { return }
                self.clearMultiSelection()
                let tabs = picked.filter { self.model.contains($0) }
                if !tabs.isEmpty { action(self, tabs) }
            }
        }
        let space = model.currentSpace
        let first = Self.copyItems(picked, titles: ("Copy \(n) Links", "Copy \(n) Links as Markdown"), hint: false) { [weak self] tabs, md in
            self?.copyLinks(tabs, markdown: md)
        } + [run("Duplicate \(n) Tabs") { chrome, tabs in for tab in tabs { chrome.model.duplicate(tab, select: false) } }]

        var placing: [NSMenuItem] = []
        let allPinned = picked.allSatisfy { $0.kind == .pinned }
        placing.append(allPinned
            ? run("Unpin \(n) Tabs") { chrome, tabs in for tab in tabs { chrome.model.move(tab, to: .tabs, index: 0) } }
            : run("Pin \(n) Tabs") { chrome, tabs in for tab in tabs where tab.kind == .normal { chrome.model.move(tab, to: .pinned, index: .max) } })
        let newGroup = run("New Group with \(n) Tabs") { chrome, tabs in
            for tab in tabs where tab.groupID != nil { chrome.model.removeFromGroup(tab) }
            chrome.newGroup(with: tabs)
        }
        newGroup.isEnabled = picked.allSatisfy { $0.kind != .favorite }
        placing.append(newGroup)
        // Move to ▸ group, folder, space.
        let move = NSMenu()
        move.autoenablesItems = false
        let groups = model.liveGroups.filter { $0.agentClient == nil }
        if !groups.isEmpty {
            let sub = NSMenu()
            for group in groups {
                let item = run(TabGroupActions.displayName(group, in: model)) { chrome, tabs in
                    guard chrome.model.groups.contains(where: { $0 === group }) else { return }
                    for tab in tabs where tab.groupID != group.id { chrome.model.arcMove(tab, toGroup: group, index: .max) }
                }
                item.image = Self.groupImage(group)
                sub.addItem(item)
            }
            move.addItem(Self.submenu("Group", sub))
        }
        if picked.contains(where: { $0.groupID != nil }) {
            move.addItem(run("Remove from Group") { chrome, tabs in for tab in tabs { chrome.model.removeFromGroup(tab) } })
        }
        if picked.allSatisfy({ $0.kind != .favorite }) {
            move.addItem(run("New Folder with \(n) Tabs") { chrome, tabs in chrome.newFolder(with: tabs) })
        }
        if model.spaces.count > 1 {
            let sub = NSMenu()
            for (index, other) in model.spaces.enumerated() where other !== space {
                let item = run(other.name) { chrome, tabs in for tab in tabs { chrome.model.move(tab, toSpaceAt: index) } }
                item.image = Self.menuImage(for: other)
                sub.addItem(item)
            }
            if move.items.count > 0 { move.addItem(.separator()) }
            move.addItem(Self.submenu("Space", sub))
        }
        if move.items.count > 0 { placing.append(Self.submenu("Move to", move)) }
        let split = run("Open in Split View") { chrome, tabs in chrome.makeSplit(tabs) }
        split.isEnabled = n <= SplitManager.maxPanes
        placing.append(split)

        let sleepers = picked.filter(\.isLive)
        let sleepSelected = run("Sleep Selected Tabs") { chrome, tabs in chrome.sleep(tabs) }
        sleepSelected.isEnabled = !sleepers.isEmpty
        let pickedIDs = Set(picked.map(\.id))
        let otherSleepers = (space.tabs + space.pinned + model.favorites).filter { !pickedIDs.contains($0.id) && $0.isLive }
        let sleepOthers = run("Sleep Other Tabs") { chrome, _ in chrome.sleep(otherSleepers) }
        sleepOthers.isEnabled = !otherSleepers.isEmpty
        let archive = run("Archive \(n) Tabs") { chrome, tabs in chrome.model.archive(tabs) }

        let others = space.tabs.filter { !pickedIDs.contains($0.id) && $0.kind == .normal }
        let closeOthers = run("Close Other Tabs") { chrome, tabs in chrome.close(others, keeping: tabs.first) }
        closeOthers.isEnabled = !others.isEmpty
        let closeAll = run("Close \(n) Tabs") { chrome, tabs in for tab in tabs { chrome.close(tab) } }

        Self.addSections([first, placing, [sleepSelected, sleepOthers, archive], [closeAll, closeOthers]], to: menu)
        return menu
    }

    // MARK: Group

    /// The header's right-click and its accessibility "Group Options".
    func groupMenu(for group: TabGroup) -> NSMenu { TabGroupMenu.make(for: group, in: controller) }

    func pinGroup(_ group: TabGroup) {
        let name = group.title.isEmpty ? TabGroupActions.displayName(group, in: model) : group.title
        let tabs = model.tabs(in: group)
        if ArcSpaceView.collapsedState(model.currentSpace) { sidebar.currentSpace?.setPinnedCollapsed(false) }
        model.arcNewFolder(named: name, with: tabs)
    }

    /// Customize ▸ the header's icon and the card's look (its colors are a row of the group menu itself).
    func groupCustomizeItem(for group: TabGroup) -> NSMenuItem {
        let sub = NSMenu()
        sub.autoenablesItems = false
        // Icon ▸ the folder, or a symbol (the space editor's set).
        let icons = NSMenu()
        let folder = ArcMenuItem("Folder") { [weak self] in self?.model.updateGroup(group, icon: .some(nil)) }
        folder.state = group.icon == nil ? .on : .off
        icons.addItem(folder)
        icons.addItem(.separator())
        for name in ArcSpaceEditor.icons where name != "circle.fill" {
            let item = ArcMenuItem(Self.symbolTitle(name)) { [weak self] in self?.model.updateGroup(group, icon: .some(name)) }
            item.image = ArcImages.symbol(name, size: 12)
            item.state = group.icon == name ? .on : .off
            icons.addItem(item)
        }
        sub.addItem(Self.submenu(group.icon == nil ? "Add Icon" : "Change Icon", icons))
        sub.addItem(.separator())
        let none = ArcMenuItem("No Color") { [weak self] in self?.model.updateGroup(group, surface: TabGroupSurface.none) }
        none.state = group.surface == .none ? .on : .off
        sub.addItem(none)
        let neutral = ArcMenuItem("Neutral") { [weak self] in self?.model.updateGroup(group, surface: .neutral) }
        neutral.state = group.surface == .neutral ? .on : .off
        sub.addItem(neutral)
        let matched = model.siteColor(for: group)
        let site = ArcMenuItem("Match Site Color") { [weak self] in
            guard let matched else { return }
            self?.model.updateGroup(group, color: matched, surface: .color)
        }
        site.isEnabled = matched != nil
        sub.addItem(site)
        return Self.submenu("Customize", sub)
    }

    // MARK: Tab menu parts

    /// Open in / Remove from Split View, and Kite's split layouts for a tab in a split.
    private func splitItems(for tab: Tab) -> [NSMenuItem] {
        let splits = controller.splits
        if let group = splits.group(for: tab) {
            let remove = ArcMenuItem("Remove from Split View") { [weak self] in
                guard let self, let group = self.splitGroup(for: tab) else { return }
                if group.count > 2 { self.controller.splitsIfLoaded?.detach(tab) } else { self.endSplit(group) }
            }
            let layout = NSMenu()
            splits.arrangeItems(for: tab, in: group).filter { !$0.isSeparatorItem && $0.title != "Remove from Split View" }
                .forEach(layout.addItem)
            return [remove, Self.submenu("Split Layout", layout)]
        }
        return splitMenuItems(for: tab).map { item in
            if item.title.hasPrefix("Open in Split View") {
                item.title = "Open in Split View"
                if tab === model.selectedTab { item.keyEquivalent = "="; item.keyEquivalentModifierMask = [.control, .shift] }
            }
            return item
        }
    }

    /// Mute Site / Unmute Site: every tab of the site in this window.
    private func muteSiteItem(for tab: Tab) -> NSMenuItem? {
        guard let host = tab.url?.host, !host.isEmpty else { return nil }
        let siteTabs = model.allTabs.filter { $0.url?.host == host }
        let muted = siteTabs.allSatisfy(\.isMuted)
        return ArcMenuItem(muted ? "Unmute Site" : "Mute Site") { [weak self] in
            for other in siteTabs where self?.model.contains(other) == true { other.setMuted(!muted) }
        }
    }

    /// Move to ▸ Favorites / Pinned — New Group or Remove from Group, Group ▸ — Folder ▸ — Space ▸, Window ▸.
    private func moveToItem(for tab: Tab, in space: Space) -> NSMenuItem {
        let sub = NSMenu()
        sub.autoenablesItems = false
        func guarded(_ title: String, _ action: @escaping (ArcChrome) -> Void) -> ArcMenuItem {
            ArcMenuItem(title) { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                action(self)
            }
        }
        var place: [NSMenuItem] = []
        if tab.kind != .favorite {
            let fav = guarded("Favorites") { $0.model.move(tab, to: .favorites, index: .max) }
            fav.isEnabled = model.favorites.count < ArcMetrics.maxFavorites
            place.append(fav)
        } else {
            place.append(guarded("Pinned") { $0.model.move(tab, to: .pinned, index: .max) })
        }

        var grouping: [NSMenuItem] = []
        if tab.kind == .normal {
            if model.group(for: tab) != nil {
                grouping.append(guarded("Remove from Group") { $0.model.removeFromGroup(tab) })
            } else {
                grouping.append(guarded("New Group") { $0.newGroup(with: [tab]) })
            }
        }
        let groups = model.liveGroups.filter { $0.id != tab.groupID && $0.agentClient == nil }
        if !groups.isEmpty {
            let list = NSMenu()
            for group in groups {
                let item = guarded(TabGroupActions.displayName(group, in: model)) { chrome in
                    guard chrome.model.groups.contains(where: { $0 === group }) else { return }
                    chrome.model.arcMove(tab, toGroup: group, index: .max)
                }
                item.image = Self.groupImage(group)
                list.addItem(item)
            }
            grouping.append(Self.submenu("Group", list))
        }

        var folders: [NSMenuItem] = []
        if tab.kind != .favorite {
            let list = NSMenu()
            for folder in space.folders where folder.id != tab.folderID && folder.agentClient == nil {
                let entry = guarded(folder.name) { $0.model.arcMove(tab, toFolder: folder, index: .max) }
                entry.image = ArcImages.symbol("folder", size: 12)
                list.addItem(entry)
            }
            if !list.items.isEmpty { list.addItem(.separator()) }
            list.addItem(guarded("New Folder") { $0.newFolder(with: [tab]) })
            folders.append(Self.submenu("Folder", list))
            if let folderID = tab.folderID, space.folder(id: folderID) != nil {
                folders.append(guarded("Remove from Folder") { chrome in
                    let items = chrome.model.currentSpace.pinnedItems(excluding: tab)
                    let index = items.firstIndex { $0.folder?.id == folderID }.map { $0 + 1 } ?? items.count
                    chrome.model.arcMoveToPinned(tab, index: index)
                })
            }
        }

        var destinations: [NSMenuItem] = []
        if model.spaces.count > 1 {
            let list = NSMenu()
            for (index, other) in model.spaces.enumerated() where other !== model.space(of: tab) {
                let entry = guarded(other.name) { $0.model.move(tab, toSpaceAt: index) }
                entry.image = Self.menuImage(for: other)
                list.addItem(entry)
            }
            destinations.append(Self.submenu("Space", list))
        }
        let windows = NSMenu()
        windows.autoenablesItems = false
        let toNew = guarded("New Window") { TabGroupActions.moveTabToNewWindow(tab, from: $0.controller) }
        toNew.isEnabled = model.allTabs.count > 1
        windows.addItem(toNew)
        let others = TabGroupActions.otherWindows(for: controller)
        if !others.isEmpty { windows.addItem(.separator()) }
        for window in others {
            windows.addItem(ArcMenuItem(TabGroupActions.windowName(window)) { [weak self, weak window] in
                guard let self, let window, self.model.contains(tab) else { return }
                TabGroupActions.moveTab(tab, from: self.controller, to: window)
            })
        }
        destinations.append(Self.submenu("Window", windows))

        Self.addSections([place, grouping, folders, destinations], to: sub)
        return Self.submenu("Move to", sub)
    }

    /// Bookmark Tab… or, for a bookmarked page, Edit Bookmark… (⌥: Remove Bookmark).
    private func bookmarkItem(for tab: Tab, active: Bool) -> [NSMenuItem]? {
        guard let url = tab.url ?? tab.homeURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let store = BookmarkStore.shared
        if store.isBookmarked(url) {
            let edit = ArcMenuItem("Edit Bookmark…") { [weak self] in self?.controller.showBookmarkManager(nil) }
            let remove = ArcMenuItem("Remove Bookmark") { store.remove(url: url) }
            remove.isAlternate = true
            remove.keyEquivalentModifierMask = [.option]
            return [edit, remove]
        }
        return [ArcMenuItem("Bookmark Tab…") { [weak self] in
            guard let self, self.model.contains(tab) else { return }
            store.add(url: url.withoutSignIn, title: tab.displayTitle)
            self.sidebar.showToast("Bookmarked")
        }]
    }

    /// Customize ▸ Rename…, Reset Name, Replace Pinned URL with Current, Open in WebKit/Chromium.
    private func customizeItem(for tab: Tab) -> NSMenuItem {
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(ArcMenuItem("Rename…") { [weak self] in
            guard let self, self.model.contains(tab) else { return }
            self.controller.promptForName(title: "Rename Tab", message: "", initial: tab.displayTitle, button: "Rename") { [weak self] name in
                guard let self, self.model.contains(tab) else { return }
                self.model.rename(tab, to: name)
            }
        })
        if let custom = tab.customTitle, !custom.isEmpty {
            sub.addItem(ArcMenuItem("Reset Name") { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                self.model.rename(tab, to: nil)
            })
        }
        if tab.kind != .normal {
            let replace = ArcMenuItem("Replace Pinned URL with Current") { [weak self] in
                guard let self, self.model.contains(tab), let url = tab.url else { return }
                tab.homeURL = url
                tab.notify(.url)
            }
            replace.isEnabled = tab.url.map { url in tab.homeURL.map { !url.arcSamePage(as: $0) } ?? true } ?? false
            sub.addItem(.separator())
            sub.addItem(replace)
        }
        if EngineMode.running != .webkit, ChromiumRuntime.shared.isStarted, let url = tab.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() {
            let onChromium = tab.webView?.isChromium ?? (tab.preferredEngine == .chromium)
            let other: EngineMode.Engine = onChromium ? .webkit : .chromium
            sub.addItem(.separator())
            sub.addItem(ArcMenuItem("Open in \(other == .webkit ? "WebKit" : "Chromium")") { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                var rules = EngineMode.siteRules
                let site = EngineMode.suffixes(of: host).dropLast().last ?? host   // the registrable part, roughly
                rules[site] = other
                EngineMode.siteRules = rules
                if let now = tab.url { tab.switchEngine(to: now) }
            })
        }
        return Self.submenu("Customize", sub)
    }

    // MARK: Actions

    /// Copy Link(s): the addresses, one per line; as Markdown `[title](url)`.
    func copyLinks(_ tabs: [Tab], markdown: Bool) { showCopied(Self.copyLinks(tabs, markdown: markdown)) }

    func showCopied(_ count: Int) {
        if count > 0 { sidebar.showToast(count == 1 ? "Copied URL" : "Copied \(count) Links") }
    }

    /// How many links it copied.
    static func copyLinks(_ tabs: [Tab], markdown: Bool) -> Int {
        let lines = tabs.compactMap { tab -> String? in
            guard let url = tab.url ?? tab.homeURL else { return nil }
            guard markdown else { return url.absoluteString }
            return "[\(tab.displayTitle.replacingOccurrences(of: "]", with: "\\]"))](\(url.absoluteString))"
        }
        guard !lines.isEmpty else { return 0 }
        let board = BrowserWindowController.clipboard
        board.clearContents()
        board.setString(lines.joined(separator: "\n"), forType: .string)
        return lines.count
    }

    func sleep(_ tabs: [Tab]) {
        for tab in tabs where model.contains(tab) && tab.isLive { model.unload(tab) }
    }

    /// Closes `tabs`; when the selected tab is among them, `keeping` is selected first (Chrome),
    /// so each close doesn't select and load a neighbor that closes next.
    func close(_ tabs: [Tab], keeping: Tab?) {
        if let keeping, model.contains(keeping), let selected = model.selectedTab, tabs.contains(selected) {
            model.select(keeping)
        }
        for tab in tabs where model.contains(tab) { close(tab) }
    }

    // MARK: Menu helpers

    /// "Copy …" with its ⌥ alternate "Copy … as Markdown" (Ardia's `copy_items`).
    static func copyItems(_ tabs: [Tab], titles: (String, String), hint: Bool,
                          copy: @escaping ([Tab], Bool) -> Void) -> [NSMenuItem] {
        let plain = ArcMenuItem(titles.0, key: hint ? "c" : "", modifiers: [.command, .shift]) { copy(tabs, false) }
        let markdown = ArcMenuItem(titles.1, key: hint ? "c" : "", modifiers: [.command, .shift, .option]) { copy(tabs, true) }
        if !hint { plain.keyEquivalentModifierMask = []; markdown.keyEquivalentModifierMask = [.option] }
        markdown.isAlternate = true
        let any = tabs.contains { ($0.url ?? $0.homeURL) != nil }
        plain.isEnabled = any
        markdown.isEnabled = any
        return [plain, markdown]
    }

    static func addSections(_ sections: [[NSMenuItem]], to menu: NSMenu) {
        for section in sections where !section.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            section.forEach(menu.addItem)
        }
    }

    static func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    static func groupImage(_ group: TabGroup) -> NSImage? {
        if let icon = group.icon { return ArcImages.symbol(icon, size: 12) }
        return group.surface == .color ? swatch(NSColor(srgbHex: group.color.ardiaHex)) : ArcImages.symbol("folder", size: 12)
    }

    /// "briefcase.fill" → "Briefcase".
    static func symbolTitle(_ name: String) -> String {
        name.replacingOccurrences(of: ".fill", with: "").split(separator: ".").map { $0.capitalized }.joined(separator: " ")
    }
}

extension TabGroupActions {
    /// A window in menus: its selected tab, and how many others it has.
    static func windowName(_ window: BrowserWindowController) -> String {
        let title = window.model.selectedTab.map { $0.isNewTabPage ? "New Tab" : $0.displayTitle } ?? AppInfo.name
        let count = window.model.stripTabs.count
        return count > 1 ? "\(title) and \(count - 1) other tab\(count == 2 ? "" : "s")" : title
    }
}

extension BrowserModel {
    /// Customize ▸ Rename… / Reset Name (nil).
    func rename(_ tab: Tab, to name: String?) {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (name?.isEmpty ?? true) ? nil : name
        guard value != tab.customTitle else { return }
        undoNote("Rename Tab")
        tab.customTitle = value
        structureDidChange()
    }

    /// Moves a whole group to another space: its tabs go to the top of that space's Today tabs,
    /// still grouped (name, color, icon and collapse state kept).
    func moveGroup(_ group: TabGroup, toSpaceAt index: Int) {
        guard spaces.indices.contains(index), spaces[index] !== currentSpace, group.agentClient == nil else { return }
        let members = tabs(in: group)
        guard !members.isEmpty else { return }
        undoNote("Move Group to Space")
        let wasSelected = members.contains { $0 === selectedTab }
        for tab in members { takeOverAgentTab(tab) }
        currentSpace.tabs.removeAll { $0.groupID == group.id }
        if let selected = currentSpace.selectedTabID, members.contains(where: { $0.id == selected }) {
            currentSpace.selectedTabID = nil
        }
        spaces[index].tabs.insert(contentsOf: members, at: 0)
        structureDidChange()
        if wasSelected {
            if let next = recentlyUsedTab(in: stripTabs, excluding: members[0]) ?? currentSpace.tabs.max(by: { $0.lastActive < $1.lastActive }) {
                select(next)
            } else {
                currentSpace.selectedTabID = nil
                structureDidChange()
            }
        }
    }
}
