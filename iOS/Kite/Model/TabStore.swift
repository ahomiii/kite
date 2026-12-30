import UIKit

/// A tab group (Safari's): a named set of tabs a window shows instead of its other tabs.
/// The window's ungrouped tabs ("N Tabs") are the group with no id. Private tabs never
/// belong to one. The Mac app's equivalent is a Space (its own tabs, pinned ones too);
/// its Chrome-style colored tab groups are runs inside one strip, which Safari has not.
struct TabGroup: Codable, Hashable {
    var id: UUID
    var title: String
}

/// The tabs of one window (scene): normal tabs, in the ungrouped list and in tab groups,
/// and private tabs. The window shows one list at a time: private tabs (`isPrivate`) or
/// the tabs of `currentGroupID`. Each list keeps its pinned tabs first. Tabs of the lists
/// not on screen hold no web view (records until shown), so a session of many groups
/// costs what its one visible tab costs.
@MainActor
final class TabStore {
    let sceneIdentifier: String
    /// Normal tabs per list, keyed by `key(groupID)`.
    private var lists: [UUID: [Tab]] = [:]
    private(set) var privateTabs: [Tab] = []
    private(set) var groups: [TabGroup] = []
    /// The group on screen (nil: the ungrouped tabs).
    private(set) var currentGroupID: UUID?
    private(set) var isPrivate = false
    /// The selected tab of each normal list (`key(groupID)`) and of the private one.
    private var selectedIDs: [UUID: UUID] = [:]
    private var selectedPrivateID: UUID?

    /// The key of the ungrouped list.
    static let ungroupedKey = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private static func key(_ groupID: UUID?) -> UUID { groupID ?? ungroupedKey }

    init(sceneIdentifier: String) {
        self.sceneIdentifier = sceneIdentifier
    }

    // MARK: Observers

    enum Event {
        case selected(Tab?)
        case inserted(Tab, Int)
        case removed(Tab, Int)
        case moved(Tab, from: Int, to: Int)
        case modeChanged(isPrivate: Bool)
        /// Everything may have changed: restored, another group on screen, groups changed.
        case reset
        case tab(Tab, Tab.Change)
    }

    private var observers: [UUID: (Event) -> Void] = [:]

    @discardableResult
    func observe(_ body: @escaping (Event) -> Void) -> UUID {
        let token = UUID()
        observers[token] = body
        return token
    }

    func removeObserver(_ token: UUID) { observers[token] = nil }

    private func emit(_ event: Event) {
        for observer in observers.values { observer(event) }
        switch event {
        case .tab(let tab, let change):
            switch change {
            // Not in the session file; private tabs never are.
            case .progress, .loading, .audio, .favicon, .snapshot, .blocked: break
            case _ where tab.isPrivate: break
            // A background tab's title ticking ("Inbox (3)", chats, timers) schedules no save:
            // it is written with the next save for anything else, or when the window leaves
            // the screen. The selected tab's title: at most every `titleDelay` seconds.
            case .title: if tab === selected { SessionStore.shared.save(self, delay: SessionStore.titleDelay) }
            default: SessionStore.shared.save(self)
            }
        default: SessionStore.shared.save(self)
        }
    }

    func tabChanged(_ tab: Tab, _ change: Tab.Change) { emit(.tab(tab, change)) }

    // MARK: Access

    /// Every normal tab: the ungrouped ones, then each group's, in group order.
    var tabs: [Tab] {
        var all = lists[Self.ungroupedKey] ?? []
        for group in groups { all += lists[group.id] ?? [] }
        return all
    }

    /// The tabs of the list on screen (private tabs, or the current group's).
    var visibleTabs: [Tab] { isPrivate ? privateTabs : (lists[Self.key(currentGroupID)] ?? []) }
    var allTabs: [Tab] { tabs + privateTabs }

    /// The normal tabs of a group (nil: the ungrouped tabs).
    func tabs(inGroup id: UUID?) -> [Tab] { lists[Self.key(id)] ?? [] }

    func group(id: UUID?) -> TabGroup? { id.flatMap { id in groups.first { $0.id == id } } }
    var currentGroup: TabGroup? { group(id: currentGroupID) }

    var selected: Tab? {
        let visible = visibleTabs
        let id = isPrivate ? selectedPrivateID : selectedIDs[Self.key(currentGroupID)]
        return visible.first { $0.id == id } ?? visible.last
    }

    /// The tab a normal list shows when it is on screen.
    func selectedTab(inGroup id: UUID?) -> Tab? {
        let list = tabs(inGroup: id)
        let selected = selectedIDs[Self.key(id)]
        return list.first { $0.id == selected } ?? list.last
    }

    func tab(id: UUID) -> Tab? { allTabs.first { $0.id == id } }

    /// The list `tab` belongs to and its pinned count.
    private func list(of tab: Tab) -> [Tab] { tab.isPrivate ? privateTabs : (lists[Self.key(tab.groupID)] ?? []) }

    private func setList(_ list: [Tab], of tab: Tab) {
        if tab.isPrivate { privateTabs = list } else { lists[Self.key(tab.groupID)] = list }
    }

    private static func pinnedCount(_ list: [Tab]) -> Int { list.prefix { $0.isPinned }.count }

    /// Whether `tab` is in the list on screen.
    func isVisible(_ tab: Tab) -> Bool {
        tab.isPrivate == isPrivate && (tab.isPrivate || tab.groupID == currentGroupID)
    }

    // MARK: Changes

    /// Opens a tab. `afterCurrent`: right after the selected tab (links), else at the end.
    /// A normal tab opens in the group on screen (or its opener's).
    @discardableResult
    func open(_ url: URL?, isPrivate: Bool? = nil, select: Bool = true, afterCurrent: Bool = false,
              opener: Tab? = nil, title: String = "") -> Tab {
        let privateMode = isPrivate ?? self.isPrivate
        let tab = Tab(url: url, title: title, isPrivate: privateMode)
        tab.store = self
        tab.opener = opener
        if !privateMode { tab.groupID = opener.flatMap { $0.isPrivate ? nil : $0.groupID } ?? currentGroupID }
        var list = self.list(of: tab)
        var index = list.count
        if afterCurrent, let current = (opener ?? selected), let at = list.firstIndex(where: { $0 === current }) {
            index = at + 1
            // After the tabs this tab already opened (Safari / Chrome order).
            while index < list.count, list[index].opener === current { index += 1 }
        }
        index = max(index, Self.pinnedCount(list))
        list.insert(tab, at: index)
        setList(list, of: tab)
        if isVisible(tab) { emit(.inserted(tab, index)) }
        if select { self.select(tab) }
        return tab
    }

    /// Adds restored tabs (SessionStore), no events per tab. Normal tabs go to the list of
    /// their `groupID` (a group that no longer exists: the ungrouped list); pinned tabs first.
    func restore(tabs: [Tab], privateTabs: [Tab], selected: UUID?, selectedPrivate: UUID?, isPrivate: Bool,
                 groups: [TabGroup] = [], currentGroup: UUID? = nil, selectedInGroups: [UUID: UUID] = [:]) {
        self.groups = groups
        let known = Set(groups.map(\.id))
        lists = [:]
        for tab in tabs {
            tab.store = self
            if let id = tab.groupID, !known.contains(id) { tab.groupID = nil }
            lists[Self.key(tab.groupID), default: []].append(tab)
        }
        for (key, list) in lists { lists[key] = list.filter(\.isPinned) + list.filter { !$0.isPinned } }
        for tab in privateTabs { tab.store = self; tab.groupID = nil }
        self.privateTabs = privateTabs.filter(\.isPinned) + privateTabs.filter { !$0.isPinned }
        currentGroupID = currentGroup.flatMap { known.contains($0) ? $0 : nil }
        selectedIDs = selectedInGroups.filter { $0.key == Self.ungroupedKey || known.contains($0.key) }
        if let selected { selectedIDs[Self.key(currentGroupID)] = selected }
        self.selectedPrivateID = selectedPrivate
        self.isPrivate = isPrivate && !privateTabs.isEmpty
        emit(.reset)
    }

    func select(_ tab: Tab) {
        let previous = selected
        if !tab.isPrivate, tab.groupID != currentGroupID {
            // A tab of another group (search, Handoff, a tab moved here): its group comes on screen.
            showGroup(tab.groupID, selecting: tab)
            return
        }
        if tab.isPrivate != isPrivate {
            isPrivate = tab.isPrivate
            emit(.modeChanged(isPrivate: isPrivate))
        }
        if tab.isPrivate { selectedPrivateID = tab.id } else { selectedIDs[Self.key(tab.groupID)] = tab.id }
        if previous !== tab { previous?.lastActive = Date() }
        tab.lastActive = Date()
        emit(.selected(tab))
    }

    func setPrivate(_ on: Bool) {
        guard on != isPrivate else { return }
        selected?.lastActive = Date()
        isPrivate = on
        emit(.modeChanged(isPrivate: on))
        emit(.selected(selected))
    }

    func close(_ tab: Tab) { remove(tab, closing: true) }

    /// Takes a tab out of this window without closing it: it moves to another window
    /// (`attach`), keeping its web view, history and state.
    func detach(_ tab: Tab) { remove(tab, closing: false) }

    /// Adds a tab detached from another window, to the list on screen (its group there
    /// means nothing here).
    func attach(_ tab: Tab, at index: Int? = nil, select: Bool = true) {
        tab.store = self
        if !tab.isPrivate { tab.groupID = currentGroupID }
        var list = self.list(of: tab)
        let pinned = Self.pinnedCount(list)
        let target = tab.isPinned ? max(0, min(index ?? pinned, pinned)) : max(pinned, min(index ?? list.count, list.count))
        list.insert(tab, at: target)
        setList(list, of: tab)
        if isVisible(tab) { emit(.inserted(tab, target)) }
        if select { self.select(tab) }
    }

    private func remove(_ tab: Tab, closing: Bool) {
        var list = self.list(of: tab)
        guard let index = list.firstIndex(where: { $0 === tab }) else { return }
        let visible = isVisible(tab)
        let wasSelected = visible && selected === tab
        let listSelected = tab.isPrivate ? nil : selectedTab(inGroup: tab.groupID)
        list.remove(at: index)
        setList(list, of: tab)
        if closing {
            RecentlyClosed.shared.record(tab, index: index, store: self)
            tab.sleep()
            TabLifecycle.shared.closed(tab)
        }
        if visible { emit(.removed(tab, index)) } else { SessionStore.shared.save(self) }
        if wasSelected {
            // Back to the opener if it's still open (Safari), else the neighbour.
            if let opener = tab.opener, list.contains(where: { $0 === opener }) { select(opener) }
            else if !list.isEmpty { select(list[min(index, list.count - 1)]) }
            else { emit(.selected(nil)) }
        } else if !visible, listSelected === tab, !list.isEmpty {
            // A list not on screen remembers its neighbour as selected.
            selectedIDs[Self.key(tab.groupID)] = list[min(index, list.count - 1)].id
        }
        if closing, tab.isPrivate, privateTabs.isEmpty,
           TabLifecycle.shared.allStores.allSatisfy({ $0.privateTabs.isEmpty }) {
            WebEngine.shared.privateTabsClosed()
        }
    }

    /// Close All (the tab overview, the tabs button): the list on screen of that mode, but
    /// its pinned tabs stay (Safari). `includingPinned`: every tab of the list.
    func closeAll(isPrivate: Bool, includingPinned: Bool = false) {
        let list = isPrivate ? privateTabs : tabs(inGroup: currentGroupID)
        for tab in list where includingPinned || !tab.isPinned { close(tab) }
    }

    /// Every tab of the window, every group's and pinned ones too (Clear History's
    /// "close all tabs"). The groups stay, empty.
    func closeEverything() {
        for tab in privateTabs { close(tab) }
        for tab in tabs { close(tab) }
    }

    /// Close Other Tabs: the list's other tabs, except pinned ones.
    func closeOthers(than tab: Tab) {
        for other in list(of: tab) where other !== tab && !other.isPinned { close(other) }
    }

    /// Close Tabs to the Right (iPad tab bar menu): unpinned tabs after `tab`.
    func closeTabs(after tab: Tab) {
        let list = self.list(of: tab)
        guard let index = list.firstIndex(where: { $0 === tab }) else { return }
        for other in list.suffix(from: index + 1) where !other.isPinned { close(other) }
    }

    /// Moves a tab within its list. Pinned tabs stay among pinned ones, others after them.
    func move(_ tab: Tab, to newIndex: Int) {
        var list = self.list(of: tab)
        guard let index = list.firstIndex(where: { $0 === tab }) else { return }
        list.remove(at: index)
        let pinned = Self.pinnedCount(list)
        let target = tab.isPinned ? max(0, min(newIndex, pinned)) : max(pinned, min(newIndex, list.count))
        list.insert(tab, at: target)
        setList(list, of: tab)
        if isVisible(tab) { emit(.moved(tab, from: index, to: target)) }
    }

    // MARK: Pinned tabs

    /// Pins (after the other pinned tabs) or unpins (first after them) a tab.
    func setPinned(_ tab: Tab, _ pinned: Bool) {
        guard tab.isPinned != pinned else { return }
        var list = self.list(of: tab)
        guard let index = list.firstIndex(where: { $0 === tab }) else { return }
        list.remove(at: index)
        let target = Self.pinnedCount(list)
        tab.isPinned = pinned
        list.insert(tab, at: target)
        setList(list, of: tab)
        if isVisible(tab) { emit(.moved(tab, from: index, to: target)) } else { SessionStore.shared.save(self) }
    }

    /// Pinned tabs of the list on screen.
    var pinnedTabs: [Tab] { visibleTabs.filter(\.isPinned) }

    // MARK: Tab groups

    /// Shows the tabs of group `id` (nil: the ungrouped tabs), leaving private mode.
    /// `openIfEmpty`: an empty group gets a new tab (the sidebar); the tab overview shows
    /// it empty instead. The group left behind drops its web views once it is off screen.
    func showGroup(_ id: UUID?, openIfEmpty: Bool = false, selecting tab: Tab? = nil) {
        let id = group(id: id)?.id
        guard id != currentGroupID || isPrivate || tab != nil else { return }
        let left = currentGroupID
        selected?.lastActive = Date()
        let changes = id != currentGroupID
        currentGroupID = id
        let leftPrivate = isPrivate
        isPrivate = false
        if let tab, !tab.isPrivate, tab.groupID == id { selectedIDs[Self.key(id)] = tab.id }
        if leftPrivate { emit(.modeChanged(isPrivate: false)) }
        if changes || leftPrivate { emit(.reset) }
        if openIfEmpty, visibleTabs.isEmpty { open(nil, isPrivate: false) }
        selected?.lastActive = Date()
        emit(.selected(selected))
        if changes, left != id { sleepGroupsOffScreen() }
    }

    /// A new group named `title` holding `members` (moved from wherever they are), shown
    /// at once. Empty `members`: an empty group (Safari's "New Empty Tab Group").
    @discardableResult
    func newGroup(title: String, with members: [Tab] = [], show: Bool = true) -> TabGroup {
        let group = TabGroup(id: UUID(), title: Self.uniqueTitle(title, among: groups.map(\.title)))
        groups.append(group)
        let current = selected
        for tab in members where !tab.isPrivate && tab.store === self {
            moveSilently(tab, toGroup: group.id)
        }
        if let current, current.groupID == group.id { selectedIDs[group.id] = current.id }
        if show { showGroup(group.id) } else { emit(.reset) }
        return group
    }

    /// Safari's "New Tab Group with N Tabs": the list on screen's tabs (normal tabs) go
    /// into a new group.
    @discardableResult
    func newGroupFromVisibleTabs(title: String) -> TabGroup? {
        guard !isPrivate else { return nil }
        return newGroup(title: title, with: visibleTabs)
    }

    func renameGroup(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let index = groups.firstIndex(where: { $0.id == id }), groups[index].title != title else { return }
        groups[index].title = title
        emit(.reset)
    }

    /// Deletes a group and closes its tabs (Safari). On screen: the ungrouped tabs come back.
    func deleteGroup(_ id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        let members = tabs(inGroup: id)
        let wasCurrent = currentGroupID == id
        groups.remove(at: index)
        lists[id] = nil
        selectedIDs[id] = nil
        for tab in members {
            RecentlyClosed.shared.record(tab, index: 0, store: self)
            tab.sleep()
            SnapshotStore.shared.remove(tab.id)
        }
        if wasCurrent {
            currentGroupID = nil
            emit(.reset)
            if visibleTabs.isEmpty, !isPrivate { open(nil, isPrivate: false) }
            emit(.selected(selected))
        } else {
            emit(.reset)
        }
    }

    /// Moves a normal tab to another group (nil: the ungrouped tabs), at its end, unpinned.
    func moveTab(_ tab: Tab, toGroup id: UUID?) {
        guard !tab.isPrivate, tab.groupID != id, id == nil || group(id: id) != nil,
              let index = list(of: tab).firstIndex(where: { $0 === tab }) else { return }
        let wasVisible = isVisible(tab)
        let wasSelected = wasVisible && selected === tab
        moveSilently(tab, toGroup: id)
        if wasVisible {
            emit(.removed(tab, index))
            if wasSelected {
                let list = visibleTabs
                if !list.isEmpty { select(list[min(index, list.count - 1)]) } else { emit(.selected(nil)) }
            }
        } else if isVisible(tab) {
            emit(.inserted(tab, visibleTabs.count - 1))
        } else {
            SessionStore.shared.save(self)
        }
        sleepGroupsOffScreen()
    }

    private func moveSilently(_ tab: Tab, toGroup id: UUID?) {
        var from = list(of: tab)
        let fromKey = Self.key(tab.groupID)
        from.removeAll { $0 === tab }
        setList(from, of: tab)
        if selectedIDs[fromKey] == tab.id { selectedIDs[fromKey] = from.last?.id }
        tab.groupID = id
        tab.isPinned = false
        var to = list(of: tab)
        to.append(tab)
        setList(to, of: tab)
    }

    /// "Work", "Work 2"… (Safari keeps group names unique).
    static func uniqueTitle(_ title: String, among existing: [String]) -> String {
        let base = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = base.isEmpty ? "Tab Group" : base
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)".lowercased()) { number += 1 }
        return "\(name) \(number)"
    }

    /// Normal tabs of groups not on screen drop their web views (pages playing audio or
    /// using the camera or microphone keep theirs), a moment later: the tab that just left
    /// the screen first gives the tab overview its picture.
    private var sleepScheduled = false

    private func sleepGroupsOffScreen() {
        guard !sleepScheduled else { return }
        sleepScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleepScheduled = false
                self.sleepOffScreenGroupsNow()
            }
        }
    }

    /// The tabs `sleepGroupsOffScreen` puts to sleep (tests call it directly).
    func sleepOffScreenGroupsNow() {
        for (key, list) in lists where key != Self.key(currentGroupID) {
            for tab in list where tab.hasWebView && TabLifecycle.canSleepOffScreen(tab) { tab.sleep() }
        }
    }

    /// Restores the last closed tab of this window (⇧⌘T, long-press +).
    @discardableResult
    func reopenClosedTab() -> Tab? {
        guard let entry = RecentlyClosed.shared.pop(for: self) else { return nil }
        return reopen(entry)
    }

    /// Reopens an entry of Recently Closed (taken out of the list) in the list on screen:
    /// at its old place when it was closed from this list, else at the end.
    @discardableResult
    func reopen(_ entry: RecentlyClosed.Entry) -> Tab {
        RecentlyClosed.shared.remove(entry)
        let isPrivateEntry = entry.isPrivate
        let tab = open(entry.url, isPrivate: isPrivateEntry, select: false, title: entry.title)
        tab.interactionState = entry.interactionState
        if tab.groupID == entry.groupID || isPrivateEntry {
            if entry.isPinned { setPinned(tab, true) }
            move(tab, to: entry.index)
        }
        select(tab)
        return tab
    }

    /// The selected tab of the list on screen in normal mode (AutoCloseTabs, SessionStore).
    var selectedIDsForSession: (current: UUID?, byGroup: [UUID: UUID], private: UUID?) {
        (selectedIDs[Self.key(currentGroupID)], selectedIDs, selectedPrivateID)
    }

    /// The selected normal tab of every list (never closed automatically).
    var selectedNormalTabs: [Tab] {
        ([nil] + groups.map(\.id)).compactMap { selectedTab(inGroup: $0) }
    }
}

/// Recently closed tabs (per window), for ⇧⌘T and the Recently Closed lists.
/// Private tabs are kept only while private tabs remain open.
@MainActor
final class RecentlyClosed {
    static let shared = RecentlyClosed()

    struct Entry: Identifiable {
        let id = UUID()
        let url: URL?
        let title: String
        let isPrivate: Bool
        let index: Int
        let interactionState: Data?
        let scene: String
        var groupID: UUID? = nil
        var isPinned = false
    }

    private(set) var entries: [Entry] = []
    static let limit = 30

    func record(_ tab: Tab, index: Int, store: TabStore) {
        guard !tab.isBlank else { return }
        let state = (tab.webView?.interactionState as? Data) ?? tab.interactionState
        entries.append(Entry(url: tab.url, title: tab.title, isPrivate: tab.isPrivate, index: index,
                             interactionState: state, scene: store.sceneIdentifier,
                             groupID: tab.groupID, isPinned: tab.isPinned))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    func pop(for store: TabStore) -> Entry? {
        guard let index = entries.lastIndex(where: { $0.scene == store.sceneIdentifier && (!$0.isPrivate || store.isPrivate) }) else { return nil }
        return entries.remove(at: index)
    }

    func remove(_ entry: Entry) { entries.removeAll { $0.id == entry.id } }

    /// The window's entries of the mode on screen, most recent first.
    func entries(for store: TabStore) -> [Entry] {
        entries.filter { $0.scene == store.sceneIdentifier && $0.isPrivate == store.isPrivate }.reversed()
    }

    func forgetPrivate() { entries.removeAll { $0.isPrivate } }
    /// Clear History and Website Data.
    func forgetAll() { entries.removeAll() }
}
