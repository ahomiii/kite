import AppKit

/// A space: its own pinned and unpinned ("Today" in Arc) tabs. Every
/// preset shows the current space's tabs only (favorites are shared by all spaces).
@MainActor
final class Space {
    let id: UUID
    var name: String
    var icon: String          // emoji or SF Symbol name
    var theme: SpaceTheme
    /// The space's color (SpaceColor.swift): the sidebar's ground and the space's icon.
    var color: SpaceColor
    /// This space's own favorites, used with "Separate favorites for each space" (nil: it has
    /// none of its own yet and gets a copy of the shared row when that setting turns on).
    /// Kept, unloaded, while the setting is off, so turning it on again brings them back.
    var ownFavorites: [Tab]?
    var pinned: [Tab] = [] { didSet { selectedPlace = .unknown } }
    var tabs: [Tab] = [] { didSet { selectedPlace = .unknown } }
    var selectedTabID: UUID? { didSet { selectedPlace = .unknown } }
    /// Arc folders in the Pinned section (their tabs stay in `pinned`, tagged with `Tab.folderID`).
    var folders: [PinnedFolder] = []

    init(id: UUID = UUID(), name: String, icon: String = "circle.fill", theme: SpaceTheme = .default, color: SpaceColor = .gray) {
        self.id = id
        self.name = name
        self.icon = icon
        self.theme = theme
        self.color = color
    }

    /// Where `selectedTab` is, until one of the three properties it depends on is set or
    /// edited. An index, not the tab: nothing is kept alive, and a closed tab can't be read.
    private enum Place { case unknown, tab(Int), pinned(Int), elsewhere }
    private var selectedPlace = Place.unknown

    /// The first of `tabs`, then `pinned`, with the selected id (nil: a favorite is selected, or
    /// nothing). Asked several times per model event and once per tab by some loops.
    var selectedTab: Tab? {
        guard let id = selectedTabID else { return nil }
        switch selectedPlace {
        // Checked again: a tab freed by the edit under way may ask before `didSet` runs.
        case .tab(let index) where index < tabs.count && tabs[index].id == id: return tabs[index]
        case .pinned(let index) where index < pinned.count && pinned[index].id == id: return pinned[index]
        case .elsewhere: return nil
        default: break
        }
        if let index = tabs.firstIndex(where: { $0.id == id }) {
            selectedPlace = .tab(index)
            return tabs[index]
        }
        if let index = pinned.firstIndex(where: { $0.id == id }) {
            selectedPlace = .pinned(index)
            return pinned[index]
        }
        selectedPlace = .elsewhere
        return nil
    }
}

/// A tab is equal only to itself (`Tab` keeps NSObject's `isEqual`): these compare pointers, where
/// `contains` and `firstIndex(of:)` send each tab an Objective-C message.
@MainActor
extension [Tab] {
    func position(of tab: Tab) -> Int? { firstIndex { $0 === tab } }
    func has(_ tab: Tab) -> Bool { contains { $0 === tab } }
}

/// Arc: a folder of pinned tabs.
@MainActor
final class PinnedFolder {
    let id: UUID
    var name: String
    var isCollapsed: Bool
    /// Number of top-level pinned tabs above the folder.
    var position: Int
    /// Arc's folder of an AI agent's tabs (AgentTabs.swift): never saved in the session.
    var agentClient: String?

    init(id: UUID = UUID(), name: String, isCollapsed: Bool = false, position: Int = .max) {
        self.id = id
        self.name = name
        self.isCollapsed = isCollapsed
        self.position = position
    }
}

/// Colors older builds gave a space (sRGB hex). Nothing draws them any more (the
/// Vertical layout's chrome is neutral); kept so sessions still load in, and round-trip
/// through, builds that read them.
struct SpaceTheme: Codable, Equatable {
    var primary: String
    var secondary: String?
    static let `default` = SpaceTheme(primary: "#ECECEC", secondary: nil)
}

/// What changed, so the chrome can update only what is needed.
enum ModelEvent {
    /// Tabs were added, removed, moved, pinned or unpinned (in any section).
    case structure
    /// The selected tab or space changed.
    case selection
    /// A property of one tab changed.
    case tab(Tab, Tab.Field)
    /// A space was added, removed, renamed or re-themed.
    case spaces
}

/// The tabs and spaces of one window.
@MainActor
final class BrowserModel {
    let isPrivate: Bool
    /// Which ephemeral data store a private window's tabs use: the user's private
    /// windows share one, private windows opened by agents another (WebEngine).
    let privateGroup: PrivateGroup
    /// The window's one favorites row (kept, unloaded, while each space has its own).
    private(set) var sharedFavorites: [Tab] = []
    /// "Separate favorites for each space" (Preferences): each space shows `Space.ownFavorites`.
    private(set) var separatesFavorites = false
    /// The favorites the window shows: the current space's own, or the shared row.
    private(set) var favorites: [Tab] {
        get { separatesFavorites ? currentSpace.ownFavorites ?? [] : sharedFavorites }
        set { if separatesFavorites { currentSpace.ownFavorites = newValue } else { sharedFavorites = newValue } }
    }
    private(set) var spaces: [Space] = []
    private(set) var currentSpaceIndex = 0
    /// Brave tab groups (TabGroups.swift).
    var groups: [TabGroup] = []
    /// Recently closed tabs for ⌘⇧T (in-memory only).
    private struct ClosedTab {
        let record: TabRecord
        /// Where it was: its list, the space of that list (nil: favorites), its place in it.
        let section: Section
        let spaceID: UUID?
        let index: Int
    }
    private var closed: [ClosedTab] = []

    /// `tab` is closing: what ⇧⌘T needs to bring it back where it is now.
    private func noteClosed(_ tab: Tab, _ record: TabRecord) {
        if let (space, index) = favoritePlace(of: tab) {
            closed.append(ClosedTab(record: record, section: .favorites, spaceID: space?.id, index: index))
        } else if let space = space(of: tab) {
            if let index = space.tabs.position(of: tab) {
                closed.append(ClosedTab(record: record, section: .tabs, spaceID: space.id, index: index))
            } else if let index = space.pinned.position(of: tab) {
                closed.append(ClosedTab(record: record, section: .pinned, spaceID: space.id, index: index))
            }
        }
        if closed.count > 25 { closed.removeFirst() }
    }
    /// ⌘Z / ⇧⌘Z (Model/BrowserUndo.swift); created with the window.
    private var undoStorage: BrowserUndo?
    var undo: BrowserUndo {
        if let undoStorage { return undoStorage }
        let undo = BrowserUndo(model: self)
        undoStorage = undo
        return undo
    }
    /// Names the user action changing the model now (no-op before the window exists).
    func undoNote(_ action: String) { undoStorage?.note(action) }
    /// Tab.close: the record that can bring the tab back, if an undo may need it.
    func undoTabWillClose(_ tab: Tab) { undoStorage?.tabWillClose(tab) }

    private var observers: [Int: (ModelEvent) -> Void] = [:]
    private var nextObserver = 0

    /// Peek (UI/Shared/Peek.swift): whether a link clicked in `tab` should open in a floating card…
    var peekPolicy: ((_ tab: Tab, _ url: URL) -> Bool)?
    /// …and shows that card for a tab that is not (yet) in the model.
    var showPeek: ((_ tab: Tab, _ opener: Tab) -> Void)?
    /// ⌥-click on a link in `tab`: opens it in split view beside `tab` (false: not handled).
    var openLinkInSplit: ((_ tab: Tab, _ url: URL) -> Bool)?
    /// The window's split views as saved (SplitManager keeps it current; a restored window starts from it).
    var splitRecords: [SplitRecord] = []

    init(isPrivate: Bool, privateGroup: PrivateGroup = .user) {
        self.isPrivate = isPrivate
        self.privateGroup = privateGroup
        spaces = [Space(name: isPrivate ? "Private" : "Personal", icon: isPrivate ? "eyeglasses" : "person.fill")]
        separatesFavorites = Preferences.shared.separateFavoritesPerSpace
        if separatesFavorites { spaces[0].ownFavorites = [] }
    }

    // MARK: Observation

    struct Token { fileprivate let id: Int }

    @discardableResult
    func observe(_ handler: @escaping (ModelEvent) -> Void) -> Token {
        nextObserver += 1
        observers[nextObserver] = handler
        return Token(id: nextObserver)
    }

    func removeObserver(_ token: Token) { observers[token.id] = nil }

    private func emit(_ event: ModelEvent) {
        for handler in observers.values { handler(event) }
        switch event {
        case .structure, .selection, .spaces, .tab(_, .audio): undoStorage?.markDirty()
        default: break
        }
        if case .tab(let tab, let field) = event {
            guard field == .title || field == .url else { return }
            // A background tab's title ticking ("Inbox (3)", a chat, a timer) is no reason to
            // rewrite the session: the next save for anything else (or the quit) takes it along.
            if field == .title, tab.id != currentSpace.selectedTabID { return }
        }
        if !isPrivate { SessionStore.shared.setNeedsSave() }
    }

    func tabDidChange(_ tab: Tab, _ field: Tab.Field) { emit(.tab(tab, field)) }

    /// For edits made outside this class (Arc folders): tabs moved or regrouped.
    /// `action`: the user action's name for Edit ▸ Undo, when it is one.
    func structureDidChange(_ action: String? = nil) {
        if let action { undoNote(action) }
        emit(.structure)
    }
    /// Tab groups changed (membership, title, color, collapse).
    func groupsDidChange(_ action: String? = nil) {
        if let action { undoNote(action) }
        emit(.structure)
    }

    // MARK: Accessors

    var currentSpace: Space { spaces[currentSpaceIndex] }

    /// Every tab in the window, favorites first.
    var allTabs: [Tab] {
        var count = separatesFavorites ? 0 : sharedFavorites.count
        for space in spaces { count += space.pinned.count + space.tabs.count + (separatesFavorites ? space.ownFavorites?.count ?? 0 : 0) }
        var all: [Tab] = []
        all.reserveCapacity(count)
        if separatesFavorites {
            for space in spaces { all += space.ownFavorites ?? [] }
        } else {
            all += sharedFavorites
        }
        for space in spaces {
            all += space.pinned
            all += space.tabs
        }
        return all
    }

    /// Where a favorite is: its space (nil: the shared row) and its place in that list.
    func favoritePlace(of tab: Tab) -> (space: Space?, index: Int)? {
        guard separatesFavorites else { return sharedFavorites.position(of: tab).map { (nil, $0) } }
        if let index = currentSpace.ownFavorites?.position(of: tab) { return (currentSpace, index) }
        for space in spaces where space !== currentSpace {
            if let index = space.ownFavorites?.position(of: tab) { return (space, index) }
        }
        return nil
    }

    var selectedTab: Tab? {
        let space = currentSpace
        if let tab = space.selectedTab { return tab }
        guard let id = space.selectedTabID else { return nil }
        return favorites.first { $0.id == id } ?? tab(id: id)
    }

    /// Without building `allTabs`.
    func tab(id: UUID) -> Tab? {
        if let tab = currentSpace.tabs.first(where: { $0.id == id }) ?? currentSpace.pinned.first(where: { $0.id == id })
            ?? favorites.first(where: { $0.id == id }) { return tab }
        for space in spaces where space !== currentSpace {
            if let tab = space.tabs.first(where: { $0.id == id }) ?? space.pinned.first(where: { $0.id == id }) { return tab }
            if separatesFavorites, let tab = space.ownFavorites?.first(where: { $0.id == id }) { return tab }
        }
        return nil
    }

    /// Tabs in the order Brave's horizontal strip and ⌃Tab cycle through them.
    var stripTabs: [Tab] { favorites + currentSpace.pinned + currentSpace.tabs }

    func space(of tab: Tab) -> Space? { spaceIndex(of: tab).map { spaces[$0] } }

    /// The space a tab is in (a favorite: with separate favorites only).
    func spaceIndex(of tab: Tab) -> Int? {
        spaces.firstIndex { $0.pinned.has(tab) || $0.tabs.has(tab) || separatesFavorites && $0.ownFavorites?.has(tab) == true }
    }

    // MARK: Tabs

    @discardableResult
    func newTab(url: URL?, select: Bool = true, after anchor: Tab? = nil) -> Tab {
        let tab = Tab(url: url, isPrivate: isPrivate)
        insert(tab, after: anchor, select: select)
        return tab
    }

    func insert(_ tab: Tab, after anchor: Tab? = nil, select: Bool = true) {
        // A page in an agent's tab opening a tab (link, window.open): the agent's too,
        // next to its other tabs, and never selected in the user's window.
        if let client = anchor?.agentClient, tab.agentClient == nil,
           isShowingAgentTabs(anchor) || AgentHeadless.isAgentModel(self) { tab.agentClient = client }
        if tab.agentClient != nil, isShowingAgentTabs(anchor) {
            insertAgentTab(tab, client: tab.agentClient!)
            return
        }
        tab.owner = self
        let space = currentSpace
        if let anchor, let index = space.tabs.position(of: anchor) {
            space.tabs.insert(tab, at: index + 1)
            // A tab opened from a grouped tab (link, New Tab to the Right,
            // Duplicate) joins its group, like Chromium.
            if let id = anchor.groupID, anchor.kind == .normal, groups.contains(where: { $0.id == id }) { tab.groupID = id }
        } else if anchor != nil, space.pinned.has(anchor!) || favorites.has(anchor!) {
            space.tabs.insert(tab, at: 0)
        } else if Preferences.shared.interface.insertsNewTabsFirst {
            space.tabs.insert(tab, at: 0)   // Arc lists Today tabs newest first.
        } else {
            space.tabs.append(tab)
        }
        emit(.structure)
        if select { self.select(tab) }
    }

    func select(_ tab: Tab) {
        // The tab leaving the screen (also in another space) was in use until now.
        let previous = selectedTab
        if previous !== tab { previous?.lastActive = Date() }
        // Another space's tab brings its space to the front, as Switch to Space does: the chrome
        // shows that space's tabs (.structure), also when the tab already is that space's selected one.
        let otherSpace = spaceIndex(of: tab).flatMap { $0 == currentSpaceIndex ? nil : $0 }
        if let otherSpace { currentSpaceIndex = otherSpace }
        guard otherSpace != nil || currentSpace.selectedTabID != tab.id else { return }
        currentSpace.selectedTabID = tab.id
        tab.lastActive = Date()
        noteUsed(tab)
        if NavJournal.enabled, NavJournal.mayRecord(tab: tab, in: self) { NavJournal.shared.noteTabSwitch(to: tab.url) }   // Net D
        if otherSpace != nil { emit(.structure) }
        emit(.selection)
    }

    func close(_ tab: Tab) {
        let wasSelected = tab === selectedTab
        let strip = wasSelected ? stripTabs : []   // only `selectNeighbor` needs it
        let position = strip.position(of: tab) ?? 0
        if isAgentTab(tab) {
            // An agent's tab (its group or folder): gone for good, not for ⇧⌘T.
            removeAgentTab(tab)
            tab.close()
            structureDidChange()
            if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
            return
        }
        undoNote("Close Tab")
        let space = space(of: tab)
        if let space, let index = space.tabs.position(of: tab) {
            let record = tab.record
            undoStorage?.noteRecord(record)
            noteClosed(tab, record)
            space.tabs.remove(at: index)
        } else if let space, space.pinned.has(tab) {
            // Closing a pinned tab in Arc only unloads it; tab strips close it.
            if Preferences.shared.interface.closingPinnedTabUnloads {
                tab.discard(evenIfAudible: true)   // the user's command: also a tab playing sound
                if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
                return
            }
            noteClosed(tab, tab.record)
            removePinned(tab, from: space)
        } else if let (favoriteSpace, index) = favoritePlace(of: tab) {
            if Preferences.shared.interface.closingPinnedTabUnloads {
                tab.discard(evenIfAudible: true)   // the user's command: also a tab playing sound
                if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
                return
            }
            noteClosed(tab, tab.record)
            if let favoriteSpace { favoriteSpace.ownFavorites?.remove(at: index) } else { sharedFavorites.remove(at: index) }
        }
        tab.close()
        emit(.structure)
        if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
    }

    /// Manually archives a tab (closes it into Recently Closed, undoable with ⌘Z and
    /// reopenable with ⇧⌘T). Pinned tabs and favorites are unpinned so archiving removes them.
    func archive(_ tab: Tab) {
        archive([tab])
    }

    /// Manually archives one or more tabs in a single undoable step.
    func archive(_ tabs: [Tab]) {
        let targets = tabs.filter { contains($0) && !isAgentTab($0) }
        guard !targets.isEmpty else { return }
        undoNote(targets.count == 1 ? "Archive Tab" : "Archive Tabs")
        for tab in targets {
            if tab.kind != .normal { move(tab, to: .tabs, index: 0) }
            close(tab)
        }
    }

    /// Unloads a tab's web view from memory while keeping the tab in place.
    func unload(_ tab: Tab) {
        guard contains(tab), tab.isLive else { return }
        let wasSelected = tab === selectedTab
        let strip = wasSelected ? stripTabs : []   // only `selectNeighbor` needs it
        let position = strip.position(of: tab) ?? 0
        tab.discard(evenIfAudible: true)   // Sleep Tab: the user's command, also for a tab playing sound
        if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
    }

    /// After the selected tab closed (or slept, or left the window): the tab used before it in this
    /// space ("Select the recently used tab after closing one", Zen's
    /// `zen.tabs.select-recently-used-on-close`), else the neighbor: to the right, else the left.
    func selectNeighbor(of tab: Tab, in strip: [Tab], at position: Int) {
        if Preferences.shared.selectRecentTabOnClose, let next = recentlyUsedTab(in: strip, excluding: tab) {
            select(next)
            return
        }
        // Arc's pinned tabs and favorites stay in the sidebar unloaded: only a live one comes forward.
        let unloads = Preferences.shared.interface.closingPinnedTabUnloads
        var position = position
        var remaining = strip.filter { $0 !== tab && (!unloads || $0.isLive || $0.kind == .normal) }
        // Agents' tabs never come forward by themselves: the user's own tabs first.
        if remaining.contains(where: isAgentTab) {
            position -= strip[..<min(position, strip.count)].filter { $0 !== tab && isAgentTab($0) }.count
            remaining.removeAll(where: isAgentTab)
            // A tab strip always shows a tab of the user's; Arc's sidebar may show none.
            if remaining.isEmpty && Preferences.shared.interface.closesWindowWithLastTab {
                newTab(url: nil)
                return
            }
        }
        // Tabs hidden in collapsed groups are skipped (Chromium); position shifts with them.
        if !groups.isEmpty, remaining.contains(where: { !isHiddenInCollapsedGroup($0) }) {
            let hidden = strip[..<min(position, strip.count)].filter { isHiddenInCollapsedGroup($0) }
            if !hidden.isEmpty {
                let kept = Set(remaining.map(ObjectIdentifier.init))
                for other in hidden where kept.contains(ObjectIdentifier(other)) { position -= 1 }
            }
            remaining.removeAll { isHiddenInCollapsedGroup($0) }
        }
        let next = remaining.indices.contains(position) ? remaining[position] : remaining.last
        if let next { select(next) } else {
            currentSpace.selectedTabID = nil
            emit(.selection)
        }
    }

    // MARK: Recently used tabs

    /// Tabs in the order the user showed them, most recent last (ids; this window only, not saved).
    private var usage: [UUID] = []

    private func noteUsed(_ tab: Tab) {
        if usage.last == tab.id { return }
        if let index = usage.lastIndex(of: tab.id) { usage.remove(at: index) }
        usage.append(tab.id)
        if usage.count > 200 { usage.removeFirst(usage.count - 200) }
    }

    /// The most recently shown tab of `candidates` other than `tab`: never an agent's tab, and a tab
    /// hidden in a collapsed group only when nothing else is left. nil: none of them was shown yet.
    func recentlyUsedTab(in candidates: [Tab], excluding tab: Tab?) -> Tab? {
        guard !usage.isEmpty else { return nil }
        var pool: [UUID: Tab] = [:]
        var hidden: [UUID: Tab] = [:]
        for other in candidates where other !== tab && !isAgentTab(other) {
            if !groups.isEmpty, isHiddenInCollapsedGroup(other) { hidden[other.id] = other } else { pool[other.id] = other }
        }
        let list = pool.isEmpty ? hidden : pool
        for id in usage.reversed() { if let found = list[id] { return found } }
        return nil
    }

    func reopenClosedTab() {
        guard let entry = closed.popLast() else { return }
        undoNote("Reopen Closed Tab")
        let tab = Tab(record: entry.record, isPrivate: isPrivate)
        undoStorage?.noteCreated(tab)
        tab.owner = self
        let space = spaces.first { $0.id == entry.spaceID } ?? currentSpace
        switch entry.section {
        case .favorites:
            // With separate favorites: back in the row of the space it was in.
            if separatesFavorites {
                var row = space.ownFavorites ?? []
                row.insert(tab, at: min(entry.index, row.count))
                space.ownFavorites = row
            } else {
                sharedFavorites.insert(tab, at: min(entry.index, sharedFavorites.count))
            }
        case .pinned:
            if space.isTopLevel(tab) {
                insertPinned(tab, into: space, at: entry.index)
            } else {   // its folder is still there
                space.pinned.insert(tab, at: min(entry.index, space.pinned.count))
            }
        case .tabs:
            space.tabs.insert(tab, at: reopenIndex(for: tab, at: entry.index, in: space))
        }
        emit(.structure)
        select(tab)
    }

    /// Where a reopened tab goes in `space.tabs`, at or near its old index, so that no other tab changes
    /// its group (Chromium): next to its group's tabs when the group is still there, else never between
    /// two tabs of a group.
    private func reopenIndex(for tab: Tab, at index: Int, in space: Space) -> Int {
        let tabs = space.tabs
        if let id = tab.groupID, groups.contains(where: { $0.id == id }),
           let first = tabs.firstIndex(where: { $0.groupID == id }), let last = tabs.lastIndex(where: { $0.groupID == id }) {
            return min(max(index, first), last + 1)
        }
        tab.groupID = nil
        return groupBoundary(atOrAfter: index, in: space)
    }

    /// Recently closed tabs, newest first (tab search, History menu).
    var recentlyClosed: [TabRecord] { closed.reversed().map(\.record) }

    /// Reopens the `index`-th entry of `recentlyClosed`.
    func reopenClosedTab(at index: Int) {
        let position = closed.count - 1 - index
        guard closed.indices.contains(position) else { return }
        let entry = closed.remove(at: position)
        closed.append(entry)
        reopenClosedTab()
    }

    /// Takes a tab out of this window without closing it (Move Tab to New Window).
    func release(_ tab: Tab) {
        undoNote("Move Tab to Window")
        let wasSelected = tab === selectedTab
        let strip = wasSelected ? stripTabs : []   // only `selectNeighbor` needs it
        let position = strip.position(of: tab) ?? 0
        takeOverAgentTab(tab)
        detach(tab)
        tab.owner = nil
        emit(.structure)
        if wasSelected { selectNeighbor(of: tab, in: strip, at: position) }
    }

    /// Moves a tab within or between sections (drag and drop).
    enum Section: Equatable { case favorites, pinned, tabs }

    func move(_ tab: Tab, to section: Section, index: Int) {
        switch (tab.kind, section) {
        case (.normal, .pinned): undoNote("Pin Tab")
        case (.pinned, .tabs): undoNote("Unpin Tab")
        case (.favorite, .tabs), (.favorite, .pinned): undoNote("Remove from Favorites")
        case (_, .favorites) where tab.kind != .favorite: undoNote("Add to Favorites")
        default: undoNote("Move Tab")
        }
        if section != .tabs { takeOverAgentTab(tab) }
        detach(tab)
        switch section {
        case .favorites:
            tab.kind = .favorite
            if tab.homeURL == nil { tab.homeURL = tab.url }
            favorites.insert(tab, at: min(max(index, 0), favorites.count))
        case .pinned:
            tab.kind = .pinned
            if tab.homeURL == nil { tab.homeURL = tab.url }
            insertPinned(tab, into: currentSpace, at: index)
        case .tabs:
            tab.kind = .normal
            tab.homeURL = nil
            currentSpace.tabs.insert(tab, at: min(max(index, 0), currentSpace.tabs.count))
        }
        emit(.structure)
    }

    /// "Move Tab to Space": to the top of that space's unpinned tabs.
    func move(_ tab: Tab, toSpaceAt index: Int) {
        guard spaces.indices.contains(index) else { return }
        undoNote("Move Tab to Space")
        let wasSelected = tab === selectedTab
        let source = space(of: tab)
        takeOverAgentTab(tab)
        detach(tab)
        tab.kind = .normal
        tab.homeURL = nil
        // Groups belong to one space: the tab leaves its group (an emptied group goes).
        tab.groupID = nil
        spaces[index].tabs.insert(tab, at: 0)
        if source?.selectedTabID == tab.id { source?.selectedTabID = nil }
        pruneGroups()
        emit(.structure)
        if wasSelected {
            if let next = recentlyUsedTab(in: stripTabs, excluding: tab) ?? currentSpace.tabs.max(by: { $0.lastActive < $1.lastActive }) {
                select(next)
            } else {
                currentSpace.selectedTabID = nil
                emit(.selection)
            }
        }
    }

    /// Takes `tab` out of every section (no event).
    func detach(_ tab: Tab) {
        for space in spaces where space.pinned.has(tab) { removePinned(tab, from: space) }
        tab.folderID = nil
        if let (space, index) = favoritePlace(of: tab) {
            if let space { space.ownFavorites?.remove(at: index) } else { sharedFavorites.remove(at: index) }
        }
        for space in spaces { space.tabs.removeAll { $0 === tab } }
    }

    // Every edit of `Space.pinned` goes through these two: Arc folders store their
    // place as the number of top-level pinned tabs above them (`PinnedFolder.position`),
    // so a top-level tab leaving or arriving above a folder moves the count with it.

    /// Removes a pinned tab; folders below it keep their place.
    private func removePinned(_ tab: Tab, from space: Space) {
        if space.isTopLevel(tab), let k = space.pinned.filter({ space.isTopLevel($0) }).firstIndex(of: tab) {
            for folder in space.folders where folder.position > k { folder.position -= 1 }
        }
        space.pinned.removeAll { $0 === tab }
    }

    /// Inserts a top-level pinned tab at `index` of `space.pinned`, before the tab
    /// that was there (after a folder sitting right above it); folders below shift down.
    private func insertPinned(_ tab: Tab, into space: Space, at index: Int) {
        tab.folderID = nil
        let index = min(max(index, 0), space.pinned.count)
        let tops = space.pinned.filter { space.isTopLevel($0) }.count
        let k = space.pinned[..<index].filter { space.isTopLevel($0) }.count
        for folder in space.folders where folder.position > k {
            folder.position = min(folder.position, tops) + 1   // positions past the end stay at the end
        }
        space.pinned.insert(tab, at: index)
    }

    func togglePin(_ tab: Tab) {
        if tab.kind == .normal { move(tab, to: .pinned, index: .max) } else { move(tab, to: .tabs, index: 0) }
    }

    func section(of tab: Tab) -> Section {
        if favoritePlace(of: tab) != nil { return .favorites }
        if currentSpace.pinned.has(tab) { return .pinned }
        return .tabs
    }

    /// "Clear Unpinned Tabs" (Arc's Clear): closes every ungrouped, unpinned tab of the
    /// current space (tabs filed in named groups and an agent's group stay).
    func clearTodayTabs() {
        let clearing = currentSpace.tabs.filter { !isAgentTab($0) && $0.groupID == nil }
        if !clearing.isEmpty { undoNote("Clear Tabs") }
        for tab in clearing {
            let record = tab.record
            undoStorage?.noteRecord(record)
            closed.append(ClosedTab(record: record, section: .tabs, spaceID: currentSpace.id, index: 0))
            tab.close()
        }
        // The same cap as one close (each record holds a back/forward list).
        if closed.count > 25 { closed.removeFirst(closed.count - 25) }
        let selectedWasToday = clearing.contains { $0.id == currentSpace.selectedTabID }
        let cleared = Set(clearing.map(ObjectIdentifier.init))
        currentSpace.tabs.removeAll { cleared.contains(ObjectIdentifier($0)) }
        emit(.structure)
        if selectedWasToday { currentSpace.selectedTabID = nil; emit(.selection) }
    }

    func selectTab(offset: Int) {
        // ⌃Tab skips tabs hidden in collapsed groups (Chromium), keeping the selected one.
        let selected = selectedTab
        let strip = groups.isEmpty ? stripTabs : stripTabs.filter { $0 === selected || !isHiddenInCollapsedGroup($0) }
        guard !strip.isEmpty else { return }
        let index = selected.flatMap { strip.position(of: $0) } ?? 0
        select(strip[(index + offset + strip.count) % strip.count])
    }

    /// ⌘1…⌘8 select that tab, ⌘9 the last one (Chrome/Brave). In Arc they pick favorites.
    func selectTab(number: Int) {
        let list = Preferences.shared.interface.numberKeysPickFavorites && !favorites.isEmpty ? favorites : stripTabs
        guard !list.isEmpty else { return }
        select(number == 9 ? list[list.count - 1] : list[min(number - 1, list.count - 1)])
    }

    /// `anchor`: the tab the copy goes next to (default: the tab itself).
    @discardableResult
    func duplicate(_ tab: Tab, after anchor: Tab? = nil, select: Bool = true) -> Tab {
        undoNote("Duplicate Tab")
        let copy = Tab(url: tab.url ?? tab.webView?.url, title: tab.title, isPrivate: isPrivate)
        undoStorage?.noteCreated(copy)
        copy.interactionState = TabState(tab.webView?.interactionState) ?? tab.interactionState
        insert(copy, after: anchor ?? tab, select: select)
        return copy
    }

    // MARK: Spaces

    func addSpace(name: String, icon: String, color: SpaceColor = .gray) {
        undoNote("New Space")
        let space = Space(name: name, icon: icon, color: color)
        // With separate favorites a new space starts with none of its own.
        if separatesFavorites { space.ownFavorites = [] }
        spaces.append(space)
        emit(.spaces)
        selectSpace(at: spaces.count - 1)
    }

    func removeSpace(at index: Int) {
        guard spaces.count > 1, spaces.indices.contains(index) else { return }
        undoNote("Delete Space")
        let own = separatesFavorites ? spaces[index].ownFavorites ?? [] : []
        for tab in own + spaces[index].pinned + spaces[index].tabs { tab.close() }
        spaces.remove(at: index)
        // A space left of the current one going away shifts it one to the left.
        if index < currentSpaceIndex { currentSpaceIndex -= 1 }
        currentSpaceIndex = min(currentSpaceIndex, spaces.count - 1)
        emit(.spaces)
        emit(.structure)
        emit(.selection)
    }

    func updateSpace(_ space: Space) {
        undoNote("Edit Space")
        emit(.spaces)
    }

    func moveSpace(from: Int, to: Int) {
        guard spaces.indices.contains(from), spaces.indices.contains(to), from != to else { return }
        undoNote("Move Space")
        let current = currentSpace
        spaces.insert(spaces.remove(at: from), at: to)
        currentSpaceIndex = spaces.firstIndex { $0 === current } ?? 0
        emit(.spaces)
    }

    func selectSpace(at index: Int) {
        guard spaces.indices.contains(index), index != currentSpaceIndex else { return }
        selectedTab?.lastActive = Date()   // in use until now: its idle time starts here
        currentSpaceIndex = index
        selectedTab?.lastActive = Date()
        if let tab = selectedTab { noteUsed(tab) }
        emit(.structure)
        emit(.selection)
    }

    // MARK: Separate favorites for each space

    /// The favorites `space` shows.
    func favorites(of space: Space) -> [Tab] { separatesFavorites ? space.ownFavorites ?? [] : sharedFavorites }

    /// "Separate favorites for each space" turned on or off. Nothing is lost either way: the
    /// shared row and every space's own favorites are all kept (the ones not shown unloaded), so
    /// turning it back shows what was there before. A space showing a favorite that is no longer
    /// shown shows the same page from its new row, else the tab used before it.
    func setSeparatesFavorites(_ on: Bool) {
        guard on != separatesFavorites else { return }
        let before = separatesFavorites ? spaces.flatMap { $0.ownFavorites ?? [] } : sharedFavorites
        separatesFavorites = on
        if on { giveSpacesFavorites() }
        let shown = Set((on ? spaces.flatMap { $0.ownFavorites ?? [] } : sharedFavorites).map(ObjectIdentifier.init))
        let hadSelection = selectedTab != nil
        for space in spaces {
            guard let id = space.selectedTabID, space.selectedTab == nil else { continue }
            let list = favorites(of: space)
            guard !list.contains(where: { $0.id == id }) else { continue }
            let old = before.first { $0.id == id }
            space.selectedTabID = old.flatMap { old in list.first { Self.samePage($0, old) } }?.id
        }
        for tab in before where !shown.contains(ObjectIdentifier(tab)) && tab.isLive { tab.discard(evenIfAudible: true) }
        if hadSelection, selectedTab == nil,
           let next = recentlyUsedTab(in: stripTabs, excluding: nil) ?? currentSpace.tabs.first(where: { !isAgentTab($0) }) {
            currentSpace.selectedTabID = next.id
        }
        undoStorage?.forgetActions()
        emit(.structure)
        emit(.selection)
        if !isPrivate { SessionStore.shared.setNeedsSave() }
    }

    /// Spaces without favorites of their own get a copy of the shared row. The current space
    /// takes the shared row's own tabs (their pages stay loaded) and the row keeps copies.
    func giveSpacesFavorites() {
        let missing = spaces.filter { $0.ownFavorites == nil }
        guard !missing.isEmpty else { return }
        let originals = sharedFavorites
        for space in missing where space !== currentSpace {
            let copies = originals.map(copyOfFavorite)
            if let id = space.selectedTabID, let index = originals.firstIndex(where: { $0.id == id }) { space.selectedTabID = copies[index].id }
            space.ownFavorites = copies
        }
        if missing.contains(where: { $0 === currentSpace }) {
            currentSpace.ownFavorites = originals
            sharedFavorites = originals.map(copyOfFavorite)
        }
    }

    private func copyOfFavorite(_ tab: Tab) -> Tab {
        var record = tab.record
        record.id = UUID()
        let copy = Tab(record: record, isPrivate: isPrivate)
        copy.owner = self
        return copy
    }

    private static func samePage(_ a: Tab, _ b: Tab) -> Bool {
        let x = a.homeURL ?? a.url, y = b.homeURL ?? b.url
        return x != nil && x == y
    }

    // MARK: Undo primitives (BrowserUndo applies entries through these: no events, no side effects)

    /// Takes `tabs` out of every list as is (folder positions untouched).
    func undoDetach(_ tabs: Set<ObjectIdentifier>) {
        guard !tabs.isEmpty else { return }
        if separatesFavorites {
            for space in spaces { space.ownFavorites?.removeAll { tabs.contains(ObjectIdentifier($0)) } }
        } else {
            sharedFavorites.removeAll { tabs.contains(ObjectIdentifier($0)) }
        }
        for space in spaces {
            space.pinned.removeAll { tabs.contains(ObjectIdentifier($0)) }
            space.tabs.removeAll { tabs.contains(ObjectIdentifier($0)) }
        }
    }

    /// The tabs of one list (favorites, a space's pinned or unpinned tabs).
    func undoList(_ container: UndoSnapshot.Container) -> [Tab] {
        switch container {
        case .favorites: return sharedFavorites
        case .spaceFavorites(let id): return (spaces.first { $0.id == id } ?? currentSpace).ownFavorites ?? []
        case .pinned(let id): return (spaces.first { $0.id == id } ?? currentSpace).pinned
        case .tabs(let id): return (spaces.first { $0.id == id } ?? currentSpace).tabs
        }
    }

    func undoSetList(_ container: UndoSnapshot.Container, _ list: [Tab]) {
        for tab in list { tab.owner = self }
        switch container {
        case .favorites: sharedFavorites = list
        case .spaceFavorites(let id): (spaces.first { $0.id == id } ?? currentSpace).ownFavorites = list
        case .pinned(let id): (spaces.first { $0.id == id } ?? currentSpace).pinned = list
        case .tabs(let id): (spaces.first { $0.id == id } ?? currentSpace).tabs = list
        }
    }

    /// Closes `tab` for an undo or redo (⇧⌘T offers it again, like any closed tab).
    func undoRemove(_ tab: Tab, record: TabRecord) {
        noteClosed(tab, record)
        if let (space, index) = favoritePlace(of: tab) {
            if let space { space.ownFavorites?.remove(at: index) } else { sharedFavorites.remove(at: index) }
        }
        for space in spaces {
            space.pinned.removeAll { $0 === tab }
            space.tabs.removeAll { $0 === tab }
        }
        tab.close()
    }

    /// A tab undo reopens is no longer in ⇧⌘T's list.
    func takeClosedRecord(_ id: UUID) { closed.removeAll { $0.record.id == id } }

    func undoInsertSpace(_ space: Space, at index: Int) {
        let index = min(max(index, 0), spaces.count)
        spaces.insert(space, at: index)
        if index <= currentSpaceIndex && spaces.count > 1 { currentSpaceIndex += 1 }
    }

    func undoMoveSpace(_ space: Space, to index: Int) {
        guard let from = spaces.firstIndex(where: { $0 === space }) else { return }
        let current = currentSpace
        spaces.remove(at: from)
        spaces.insert(space, at: min(max(index, 0), spaces.count))
        currentSpaceIndex = spaces.firstIndex { $0 === current } ?? 0
    }

    func undoRemoveSpace(_ space: Space) {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0 === space }) else { return }
        let current = currentSpace
        spaces.remove(at: index)
        currentSpaceIndex = spaces.firstIndex { $0 === current } ?? min(currentSpaceIndex, spaces.count - 1)
    }

    func undoSetCurrentSpace(_ space: Space) {
        if let index = spaces.firstIndex(where: { $0 === space }) { currentSpaceIndex = index }
    }

    /// After an undo or redo: a valid selection, then one round of events.
    func undoDidApply(keepingNoSelection: Bool = false) {
        if separatesFavorites { for space in spaces where space.ownFavorites == nil { space.ownFavorites = [] } }
        for space in spaces {
            if let id = space.selectedTabID, space.selectedTab == nil, !favorites.contains(where: { $0.id == id }) {
                space.selectedTabID = nil
            }
        }
        if selectedTab == nil, !keepingNoSelection, let next = (currentSpace.tabs + currentSpace.pinned + favorites)
            .filter({ !isAgentTab($0) }).max(by: { $0.lastActive < $1.lastActive }) {
            currentSpace.selectedTabID = next.id
        }
        selectedTab?.lastActive = Date()
        emit(.spaces)
        emit(.structure)
        emit(.selection)
    }

    // MARK: Session

    /// The window as saved in the session: agents' tabs, groups and folders left out.
    var record: WindowRecord {
        let own = { (tabs: [Tab]) in tabs.filter { !self.isAgentTab($0) && $0.agentClient == nil }.map(\.record) }
        let groups = groups.filter { $0.agentClient == nil }
        return WindowRecord(favorites: own(sharedFavorites),
                     spaces: spaces.map { space in
                         let folders = space.folders.filter { $0.agentClient == nil }
                         var selected = space.selectedTabID
                         if let id = selected, let tab = (space.pinned + space.tabs + favorites).first(where: { $0.id == id }),
                            isAgentTab(tab) || tab.agentClient != nil { selected = nil }
                         return SpaceRecord(id: space.id, name: space.name, icon: space.icon, theme: space.theme,
                                     pinned: own(space.pinned), tabs: own(space.tabs),
                                     selected: selected,
                                     folders: folders.isEmpty ? nil : folders.map {
                                         FolderRecord(id: $0.id, name: $0.name, collapsed: $0.isCollapsed, position: $0.position)
                                     },
                                     color: space.color.isNeutral ? nil : space.color.rawValue,
                                     favorites: space.ownFavorites.map(own))
                     },
                     currentSpace: currentSpaceIndex, frame: nil,
                     groups: groups.isEmpty ? nil : groups.map(\.record),
                     splits: splitRecords.isEmpty ? nil : splitRecords)
    }

    convenience init(record: WindowRecord) {
        self.init(isPrivate: false)
        sharedFavorites = record.favorites.map { Tab(record: $0) }
        let restored = record.spaces.map { r -> Space in
            let space = Space(id: r.id, name: r.name, icon: r.icon, theme: r.theme,
                              color: r.color.flatMap(SpaceColor.init(rawValue:)) ?? .gray)
            space.ownFavorites = r.favorites.map { $0.map { Tab(record: $0) } }
            space.pinned = r.pinned.map { Tab(record: $0) }
            space.tabs = r.tabs.map { Tab(record: $0) }
            space.selectedTabID = r.selected
            space.folders = (r.folders ?? []).map {
                PinnedFolder(id: $0.id, name: $0.name, isCollapsed: $0.collapsed, position: $0.position)
            }
            return space
        }
        if !restored.isEmpty { spaces = restored }
        currentSpaceIndex = min(max(record.currentSpace, 0), spaces.count - 1)
        groups = (record.groups ?? []).map(TabGroup.init(record:))
        for tab in sharedFavorites { tab.owner = self }
        for space in spaces { for tab in space.ownFavorites ?? [] { tab.owner = self } }
        splitRecords = record.splits ?? []
        for tab in allTabs { tab.owner = self }
        if separatesFavorites { giveSpacesFavorites() }
    }
}
