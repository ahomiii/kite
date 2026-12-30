import AppKit

/// Chromium tab group colors (the nine `TabGroupColorId`s), light/dark.
enum TabGroupColor: String, Codable, CaseIterable {
    case grey, blue, red, yellow, green, pink, purple, cyan, orange

    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// (light, dark) sRGB, from Chromium's `kColorTabGroupTabStripFrameActive*`.
    var hex: (UInt32, UInt32) {
        switch self {
        case .grey: (0x5F6368, 0xBDC1C6)
        case .blue: (0x1A73E8, 0x8AB4F8)
        case .red: (0xD93025, 0xF28B82)
        case .yellow: (0xF9AB00, 0xFDD663)
        case .green: (0x1E8E3E, 0x81C995)
        case .pink: (0xD01884, 0xFF8BCB)
        case .purple: (0x9334E6, 0xC58AF9)
        case .cyan: (0x007B83, 0x78D9EC)
        case .orange: (0xFA903E, 0xFCAD70)
        }
    }

    /// Ardia's group tint (`ardia-theme` `group_palette`): one color for light and dark. The Vertical
    /// sidebar's group cards and folder icons use it.
    var ardiaHex: UInt32 {
        switch self {
        case .grey: 0x8E8E93
        case .blue: 0x4C8DF6
        case .red: 0xE5534B
        case .yellow: 0xE3B341
        case .green: 0x3FB06C
        case .pink: 0xDB61A2
        case .purple: 0x9B6CF0
        case .cyan: 0x35B8C6
        case .orange: 0xEE8434
        }
    }

    /// Ardia's "Match Site Color": the palette color whose hue is nearest a page's theme color
    /// (nil for greys, near-black and near-white, and grey itself never matches).
    static func nearest(to color: NSColor) -> TabGroupColor? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: nil)
        // HSL lightness and saturation, as Ardia measures them.
        let l = b * (1 - s / 2)
        let sl = (l == 0 || l == 1) ? 0 : (b - l) / min(l, 1 - l)
        guard sl >= 0.18, l >= 0.12, l <= 0.92 else { return nil }
        func hue(_ c: TabGroupColor) -> CGFloat {
            var ch: CGFloat = 0
            NSColor(srgbHex: c.ardiaHex).getHue(&ch, saturation: nil, brightness: nil, alpha: nil)
            return ch
        }
        func gap(_ c: TabGroupColor) -> CGFloat {
            let apart = abs(hue(c) - h) * 360
            return min(apart, 360 - apart)
        }
        return allCases.filter { $0 != .grey }.min { gap($0) < gap($1) }
    }
}

extension NSColor {
    convenience init(srgbHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// How a group's card is painted (Ardia's Customize ▸ Color): in its color, in the sidebar's
/// neutral wash ("Neutral"), or with no card at all ("None").
enum TabGroupSurface: String, Codable {
    case color, neutral, none
}

/// A named, colored, collapsible run of adjacent tabs (Chrome/Brave tab groups).
@MainActor
final class TabGroup {
    let id: UUID
    var title: String
    var color: TabGroupColor
    var isCollapsed: Bool
    /// Ardia's card style: the group color, neutral, or none (Vertical sidebar).
    var surface: TabGroupSurface = .color
    /// An SF Symbol shown instead of the folder icon (Customize ▸ Change Icon…); nil = the folder.
    var icon: String?
    /// The group of an AI agent's tabs (AgentTabs.swift): never saved in the session.
    var agentClient: String?

    init(id: UUID = UUID(), title: String = "", color: TabGroupColor, isCollapsed: Bool = false,
         surface: TabGroupSurface = .color, icon: String? = nil) {
        self.id = id
        self.title = title
        self.color = color
        self.isCollapsed = isCollapsed
        self.surface = surface
        self.icon = icon
    }

    convenience init(record: TabGroupRecord) {
        self.init(id: record.id, title: record.title, color: record.color, isCollapsed: record.collapsed,
                  surface: record.surface ?? .color, icon: record.icon)
    }

    var record: TabGroupRecord {
        TabGroupRecord(id: id, title: title, color: color, collapsed: isCollapsed,
                       surface: surface == .color ? nil : surface, icon: icon)
    }
}

struct TabGroupRecord: Codable, Equatable {
    var id: UUID
    var title: String
    var color: TabGroupColor
    var collapsed: Bool
    /// nil in older sessions and for `.color`.
    var surface: TabGroupSurface? = nil
    var icon: String? = nil
}

/// Group operations. Group members are always adjacent normal tabs of the
/// current space; every change emits one `.structure` event.
@MainActor
extension BrowserModel {
    /// Whether `tab` is still one of this window's tabs (menus and drags check it
    /// before acting: the tab may have closed or moved meanwhile).
    func contains(_ tab: Tab) -> Bool { tab.owner === self && (favorites.has(tab) || spaceIndex(of: tab) != nil) }

    /// The group `tab` belongs to (pinned tabs are never grouped).
    func group(for tab: Tab) -> TabGroup? {
        guard tab.kind == .normal, let id = tab.groupID else { return nil }
        return groups.first { $0.id == id }
    }

    func group(id: UUID) -> TabGroup? { groups.first { $0.id == id } }

    /// Tabs of `group`, in strip order.
    func tabs(in group: TabGroup) -> [Tab] {
        currentSpace.tabs.filter { $0.groupID == group.id }
    }

    /// Groups that still have tabs, in strip order.
    var liveGroups: [TabGroup] {
        var seen = Set<UUID>()
        var result: [TabGroup] = []
        for tab in currentSpace.tabs {
            guard let id = tab.groupID, !seen.contains(id), let group = group(id: id) else { continue }
            seen.insert(id)
            result.append(group)
        }
        return result
    }

    /// Next color not used yet (Chrome cycles through the palette).
    private func nextGroupColor() -> TabGroupColor {
        let used = Set(liveGroups.map(\.color))
        return TabGroupColor.allCases.first { !used.contains($0) } ?? TabGroupColor.allCases[liveGroups.count % 9]
    }

    /// "Add tab to new group": the tabs move together at the first one's position.
    @discardableResult
    func createGroup(with members: [Tab], title: String = "", color: TabGroupColor? = nil, id: UUID = UUID()) -> TabGroup {
        // Pinned tabs leave the pinned section first (Chrome unpins them). Each move
        // emits `.structure`, whose handlers normalize and prune groups: the new
        // group must not exist yet, or it would be pruned before it has members.
        undoNote("Add to New Group")
        for tab in members where tab.kind != .normal { move(tab, to: .tabs, index: 0) }
        let group = TabGroup(id: id, title: title, color: color ?? nextGroupColor())
        groups.append(group)
        let list = currentSpace.tabs
        let wanted = Set(members.map(ObjectIdentifier.init))
        var before: [Tab] = [], moving: [Tab] = [], after: [Tab] = []
        for tab in list {
            if wanted.contains(ObjectIdentifier(tab)) { moving.append(tab) }
            else if moving.isEmpty { before.append(tab) } else { after.append(tab) }
        }
        for tab in moving {
            takeOverAgentTab(tab)
            tab.groupID = group.id
        }
        currentSpace.tabs = before + moving + after
        pruneGroups()
        groupsDidChange()
        return group
    }

    /// Adds `tab` at the end of `group` (or at `index` within the strip's normal tabs).
    func add(_ tab: Tab, to group: TabGroup) {
        undoNote("Add Tab to Group")
        if tab.kind != .normal { move(tab, to: .tabs, index: 0) }
        if group.agentClient == nil { takeOverAgentTab(tab) }
        currentSpace.tabs.removeAll { $0 === tab }
        tab.groupID = group.id
        group.isCollapsed = false
        let last = currentSpace.tabs.lastIndex { $0.groupID == group.id }
        currentSpace.tabs.insert(tab, at: last.map { $0 + 1 } ?? currentSpace.tabs.count)
        pruneGroups()
        groupsDidChange()
    }

    /// "Remove from group": like Chromium's `TabStripModel::RemoveFromGroup`, the
    /// tab moves to the group's nearest edge (left half → before the group,
    /// right half → after it), so the group stays contiguous.
    func removeFromGroup(_ tab: Tab) {
        guard let id = tab.groupID else { return }
        undoNote("Remove from Group")
        let list = currentSpace.tabs
        guard let index = list.firstIndex(of: tab), let first = list.firstIndex(where: { $0.groupID == id }),
              let last = list.lastIndex(where: { $0.groupID == id }) else { return }
        takeOverAgentTab(tab)
        currentSpace.tabs.remove(at: index)
        tab.groupID = nil
        if index < (first + last) / 2 {
            currentSpace.tabs.insert(tab, at: first)
        } else {
            let end = currentSpace.tabs.lastIndex { $0.groupID == id }
            currentSpace.tabs.insert(tab, at: end.map { $0 + 1 } ?? currentSpace.tabs.count)
        }
        pruneGroups()
        groupsDidChange()
    }

    /// Moves every tab of `group` (in order) so the block starts at `index` of the
    /// current space's tabs counted without the group's own tabs. A target inside
    /// another group snaps to that group's end. Drag of a group chip.
    func moveGroup(_ group: TabGroup, toIndex index: Int) {
        let members = tabs(in: group)
        guard !members.isEmpty else { return }
        var others = currentSpace.tabs.filter { $0.groupID != group.id }
        var target = min(max(index, 0), others.count)
        while target > 0, target < others.count, let id = others[target].groupID, others[target - 1].groupID == id {
            target += 1
        }
        others.insert(contentsOf: members, at: target)
        guard others.map(\.id) != currentSpace.tabs.map(\.id) else { return }
        undoNote("Move Group")
        currentSpace.tabs = others
        groupsDidChange()
    }

    /// The index (into the tabs of `space`, default the current one) at or after `index` that is not
    /// inside a group: where a tab or group from elsewhere may be inserted
    /// without joining or splitting a group.
    func groupBoundary(atOrAfter index: Int, in space: Space? = nil) -> Int {
        let tabs = (space ?? currentSpace).tabs
        var target = min(max(index, 0), tabs.count)
        while target > 0, target < tabs.count, let id = tabs[target].groupID, tabs[target - 1].groupID == id {
            target += 1
        }
        return target
    }

    /// True for a tab the strips don't show: a member of a collapsed group.
    func isHiddenInCollapsedGroup(_ tab: Tab) -> Bool {
        group(for: tab)?.isCollapsed ?? false
    }

    /// Chromium's `GetNextExpandedActiveTab`: the nearest strip tab right of
    /// `tab` (else left of it) that is neither in `group` nor hidden in a
    /// collapsed group.
    func nearestTab(outside group: TabGroup?, from tab: Tab) -> Tab? {
        let strip = stripTabs
        let index = strip.firstIndex(of: tab) ?? 0
        func eligible(_ candidate: Tab) -> Bool {
            candidate !== tab && (group == nil || candidate.groupID != group?.id || candidate.kind != .normal)
                && !isHiddenInCollapsedGroup(candidate)
        }
        return strip[min(index, strip.count)...].first(where: eligible) ?? strip[..<min(index, strip.count)].last(where: eligible)
    }

    func ungroup(_ group: TabGroup) {
        guard group.agentClient == nil else { return }
        undoNote("Ungroup")
        for tab in allTabs where tab.groupID == group.id { tab.groupID = nil }
        groups.removeAll { $0 === group }
        groupsDidChange()
    }

    func setCollapsed(_ group: TabGroup, _ collapsed: Bool) {
        guard group.isCollapsed != collapsed else { return }
        group.isCollapsed = collapsed
        // Collapsing the group of the selected tab selects the next visible tab
        // outside it; with none, Chrome opens a new tab (`BrowserTabStripController::
        // ToggleTabGroupCollapsedState`).
        // The Vertical sidebar keeps showing the selected tab inside the collapsed group instead.
        if collapsed, !Preferences.shared.interface.collapsedGroupsShowSelectedTab,
           let selected = selectedTab, selected.groupID == group.id {
            if let next = nearestTab(outside: group, from: selected) {
                select(next)
            } else {
                groupsDidChange()
                newTab(url: nil)
                return
            }
        }
        groupsDidChange()
    }

    func updateGroup(_ group: TabGroup, title: String? = nil, color: TabGroupColor? = nil,
                     surface: TabGroupSurface? = nil, icon: String?? = nil) {
        if let title, title != group.title { undoNote("Rename Group") }
        if (color.map { $0 != group.color } ?? false) || (surface.map { $0 != group.surface } ?? false) {
            undoNote("Change Group Color")
        }
        if let icon, icon != group.icon { undoNote("Change Group Icon") }
        if let title { group.title = title }
        if let color { group.color = color }
        if let surface { group.surface = surface }
        if let icon { group.icon = icon }
        groupsDidChange()
    }

    /// The name typed in the group's header (the group may have closed meanwhile).
    func renameGroup(_ group: TabGroup, to name: String) {
        guard groups.contains(where: { $0 === group }), name != group.title else { return }
        updateGroup(group, title: name)
    }

    /// Ardia's "Duplicate Group": a copy of the group (name, color, icon) with a copy of each
    /// tab, right after the group. The copies load as they are opened.
    @discardableResult
    func duplicateGroup(_ group: TabGroup) -> TabGroup? {
        let members = tabs(in: group)
        guard let last = members.last, group.agentClient == nil else { return nil }
        undoNote("Duplicate Group")
        let copy = TabGroup(title: group.title, color: group.color, surface: group.surface, icon: group.icon)
        var anchor = last
        var twins: [Tab] = []
        for tab in members {
            // `duplicate` puts the copy after `anchor`, in the anchor's group (each insert prunes groups
            // without tabs, so the new group is added once its tabs are in place).
            let twin = duplicate(tab, after: anchor, select: false)
            twin.customTitle = tab.customTitle
            twins.append(twin)
            anchor = twin
        }
        groups.append(copy)
        for twin in twins { twin.groupID = copy.id }
        pruneGroups()
        groupsDidChange()
        return copy
    }

    enum TabSortKey { case site, title }

    /// Ardia's "Sort Tabs" ▸ By Site / By Title for a group's tabs (stable: equal keys keep their order).
    func sortTabs(in group: TabGroup, by key: TabSortKey) {
        let members = tabs(in: group)
        let sorted = Self.sorted(members, by: key)
        guard sorted.map(\.id) != members.map(\.id), let first = currentSpace.tabs.firstIndex(of: members[0]) else { return }
        undoNote("Sort Tabs")
        var list = currentSpace.tabs.filter { $0.groupID != group.id }
        list.insert(contentsOf: sorted, at: min(first, list.count))
        currentSpace.tabs = list
        groupsDidChange()
    }

    /// Whether sorting `tabs` by `key` would change their order (the menu item is off when not).
    static func sortChanges(_ tabs: [Tab], by key: TabSortKey) -> Bool {
        sorted(tabs, by: key).map(\.id) != tabs.map(\.id)
    }

    static func sorted(_ tabs: [Tab], by key: TabSortKey) -> [Tab] {
        func sortKey(_ tab: Tab) -> String {
            switch key {
            case .site:
                var host = (tab.url ?? tab.homeURL)?.host?.lowercased() ?? "~"
                if host.hasPrefix("www.") { host.removeFirst(4) }
                return host
            case .title: return tab.displayTitle.lowercased()
            }
        }
        return tabs.enumerated().sorted { a, b in
            let ka = sortKey(a.element), kb = sortKey(b.element)
            return ka == kb ? a.offset < b.offset : ka.localizedStandardCompare(kb) == .orderedAscending
        }.map(\.element)
    }

    /// The color a group would take from its tabs' page colors (Ardia's "Match Site Color").
    func siteColor(for group: TabGroup) -> TabGroupColor? {
        for tab in tabs(in: group) {
            if let theme = tab.webView?.themeColor, let color = TabGroupColor.nearest(to: theme) { return color }
        }
        return nil
    }

    /// Re-applies membership after a drag: `tab` joins `group` (nil = none).
    func setGroup(_ group: TabGroup?, for tab: Tab) {
        guard tab.groupID != group?.id else { return }
        undoNote("Move Tab")
        if group?.agentClient == nil { takeOverAgentTab(tab) }
        tab.groupID = tab.kind == .normal ? group?.id : nil
        pruneGroups()
        groupsDidChange()
    }

    /// Keeps groups contiguous after other code inserted tabs (links opened
    /// from a grouped tab, ⌘⇧T): an ungrouped tab between two members of the
    /// same group joins it. No event is emitted (callers are already
    /// handling a `.structure` event).
    func normalizeGroups() {
        guard !groups.isEmpty else { return }
        let tabs = currentSpace.tabs
        for (index, tab) in tabs.enumerated() where tab.groupID == nil && index > 0 && index + 1 < tabs.count {
            if let left = tabs[index - 1].groupID, left == tabs[index + 1].groupID {
                tab.groupID = left
            }
        }
        pruneGroups()
    }

    /// Drops groups without tabs and splits runs that are no longer adjacent
    /// (a stray member is ungrouped).
    func pruneGroups() {
        var seenEnded = Set<UUID>()
        var current: UUID?
        for tab in currentSpace.tabs {
            if let id = tab.groupID, group(id: id) == nil { tab.groupID = nil }
            if tab.groupID != current {
                if let current { seenEnded.insert(current) }
                if let id = tab.groupID, seenEnded.contains(id) { tab.groupID = nil }
                current = tab.groupID
            }
        }
        for tab in currentSpace.pinned where tab.groupID != nil { tab.groupID = nil }
        for tab in favorites where tab.groupID != nil { tab.groupID = nil }
        guard !groups.isEmpty else { return }
        var live = Set<UUID>()
        for tab in allTabs { if let id = tab.groupID { live.insert(id) } }
        // Keep groups referenced by recently closed tabs? No: Chrome forgets empty groups.
        groups.removeAll { !live.contains($0.id) }
    }
}

