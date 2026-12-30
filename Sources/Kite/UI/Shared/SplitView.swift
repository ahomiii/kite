import AppKit
import WebKit

/// Split view (Zen's): two to four tabs shown together in the page area, in every preset,
/// side by side, stacked or in a grid (`SplitLayout.swift` holds the arrangement). Each pane
/// keeps its own tab; the selected tab is the focused pane, so the address bar and toolbar
/// follow it. Closing a pane gives its room to its neighbors; a split of one pane ends. A
/// pane's tab going to sleep (tab lifecycle, Task Manager, a crash) does not: its web view
/// comes back when the split is shown. Groups are saved with the window (`model.splitRecords`).
///
/// Ways in: Add Split View (⌃⇧=, the command bar), several selected tabs ▸ Open in Split View,
/// a tab dragged from the sidebar onto an edge of the page or of a pane (Vertical), ⌥-click on
/// a link (`openLink`), a tab's context menu, the Peek's split button and agents.
@MainActor
final class SplitManager {
    /// Zen's limit.
    static let maxPanes = 4

    unowned let controller: BrowserWindowController
    private(set) var groups: [SplitGroup] = []
    /// The tab group each split's unpinned panes were in together (nil: in none); no entry before the first look.
    private var homes: [UUID: UUID?] = [:]
    /// A split is being put together: its panes may be in different places for a moment.
    private var isArranging = false
    private(set) lazy var view = SplitPageView(manager: self)
    var model: BrowserModel { controller.model }

    init(controller: BrowserWindowController) { self.controller = controller }

    func group(for tab: Tab) -> SplitGroup? { groups.first { $0.contains(tab) } }

    /// The group whose panes are on screen (the selected tab's).
    var visible: SplitGroup? { model.selectedTab.flatMap { group(for: $0) } }

    /// The visible split has room for another pane (or there is none).
    var canAddPane: Bool { visible.map { $0.count < Self.maxPanes } ?? true }

    // MARK: Making splits

    /// Shows `first` and `second` side by side (`first` on the left) and focuses `focus`
    /// (default: `first`).
    func makeSplit(_ first: Tab, _ second: Tab, focus: Tab? = nil) {
        split([first, second], focus: focus)
    }

    /// Shows `tabs` (two to four, in reading order) together in `layout` and focuses `focus`
    /// (default: the first). The panes belong to one space: a tab of another space moves to
    /// the first unpinned tab's, except a pinned one, which stays where it is pinned and gives
    /// the split a copy of its page. A tab that was in another split leaves it. The others join
    /// `anchor` (default: the first) where it is in the tab list, in its tab group or outside any.
    func split(_ requested: [Tab], layout: SplitLayout = .columns, focus: Tab? = nil, anchor: Tab? = nil) {
        var tabs: [Tab] = []
        for tab in requested where !tabs.contains(where: { $0 === tab }) { tabs.append(tab) }
        guard (2...Self.maxPanes).contains(tabs.count), tabs.allSatisfy({ model.allTabs.contains($0) }) else { return }
        model.undoNote("Split View")
        var focus = focus ?? tabs[0]
        // Opening (not re-pairing): the page on screen stays, its new partners scale in.
        let shownAlone = visible == nil ? model.selectedTab : nil
        tabs = gather(tabs, focus: &focus)
        for tab in tabs { if let old = group(for: tab) { take(tab, outOf: old) } }
        isArranging = true
        defer { isArranging = false }
        // Spared by the live-tab cap that the selection below runs.
        for tab in tabs { tab.keepAlive = true }
        model.select(focus)
        placeAdjacent(tabs, around: anchor ?? tabs[0])
        let group = SplitGroup(tabs: tabs, layout: layout)
        groups.append(group)
        noteHome(of: group)
        updateKeepAlive()
        changed()
        if model.selectedTab !== focus { model.select(focus) }
        if let shownAlone { view.animateOpen(keeping: shownAlone) }
    }

    /// Adds `tab` to `group` on `edge` of `target`'s pane and focuses it. False when the group is
    /// full or `tab` can't join (it then stays as it was).
    @discardableResult
    func add(_ tab: Tab, to group: SplitGroup, beside target: Tab, edge: SplitEdge) -> Bool {
        guard groups.contains(where: { $0 === group }), group.contains(target), !group.contains(tab),
              group.count < Self.maxPanes, model.allTabs.contains(tab) else { return false }
        model.undoNote("Split View")
        var focus = tab
        let gathered = gather([target, tab], focus: &focus)
        guard gathered.count == 2 else { return false }
        let joining = gathered[1]
        if let old = self.group(for: joining), old !== group { take(joining, outOf: old) }
        isArranging = true
        defer { isArranging = false }
        guard group.insert(joining, beside: target, edge: edge) else { return false }
        joining.keepAlive = true
        let wasShown = group === visible
        model.select(joining)
        placeAdjacent(group.tabs, around: gathered[0])
        noteHome(of: group)
        updateKeepAlive()
        changed()
        if wasShown { view.animateAppear(joining) }
        return true
    }

    /// `tab` takes `pane`'s place in its split; `pane` stays open on its own.
    func replace(_ pane: Tab, with tab: Tab) {
        guard let group = group(for: pane), !group.contains(tab), model.allTabs.contains(tab) else { return }
        model.undoNote("Split View")
        var focus = tab
        let gathered = gather([pane, tab], focus: &focus)
        guard gathered.count == 2 else { return }
        let joining = gathered[1]
        if let old = self.group(for: joining) { take(joining, outOf: old) }
        guard groups.contains(where: { $0 === group }), group.contains(pane) else { return }
        isArranging = true
        defer { isArranging = false }
        group.replace(pane, with: joining)
        pane.keepAlive = false
        joining.keepAlive = true
        model.select(joining)
        placeAdjacent(group.tabs, around: group.tabs.first { $0 !== joining })
        noteHome(of: group)
        updateKeepAlive()
        changed()
    }

    /// Brings `tabs` into one space (see `split`): the current space when one of them is in it,
    /// else the first unpinned tab's. A pinned tab elsewhere is replaced by a copy.
    private func gather(_ tabs: [Tab], focus: inout Tab) -> [Tab] {
        let spaces = tabs.map { model.space(of: $0) }
        let distinct = Set(spaces.compactMap { $0.map(ObjectIdentifier.init) })
        guard distinct.count > 1 else { return tabs }
        let anchorIndex = tabs.indices.first { spaces[$0] === model.currentSpace && tabs[$0].kind == .normal }
            ?? tabs.indices.first { spaces[$0] === model.currentSpace }
            ?? tabs.indices.first { tabs[$0].kind == .normal && spaces[$0] != nil }
            ?? tabs.indices.first { spaces[$0] != nil } ?? 0
        guard let space = spaces[anchorIndex], let spaceIndex = model.spaces.firstIndex(where: { $0 === space }) else { return tabs }
        if space !== model.currentSpace { model.select(tabs[anchorIndex]) }
        var result = tabs
        var previous = tabs[anchorIndex]
        for (index, tab) in tabs.enumerated() {
            guard let own = spaces[index], own !== space else {
                if spaces[index] != nil { previous = tab }
                continue
            }
            if tab.kind == .pinned {
                let copy = model.duplicate(tab, after: previous, select: false)
                if focus === tab { focus = copy }
                result[index] = copy
                previous = copy
            } else {
                model.move(tab, toSpaceAt: spaceIndex)
                previous = tab
            }
        }
        return result
    }

    /// Unpinned panes sit next to each other in the tab list, in reading order (one row in the
    /// Vertical sidebar, neighbors in a tab strip). Panes of different tab groups (or in one and in
    /// none) all go where `anchor` is and share its group: moved without it, a grouped tab would
    /// stand outside its group, and the group, no longer in one piece, would lose its other tabs.
    private func placeAdjacent(_ tabs: [Tab], around anchor: Tab? = nil) {
        let space = model.currentSpace
        let listed = tabs.filter { space.tabs.contains($0) }
        guard listed.count > 1 else { return }
        if listed.contains(where: { $0.groupID != listed[0].groupID }) {
            // An agent's group holds its own tabs only.
            guard !listed.contains(where: { model.group(for: $0)?.agentClient != nil }) else { return }
            let home = listed.first { $0 === anchor } ?? listed[0]
            guard let at = space.tabs.firstIndex(of: home) else { return }
            func isPane(_ tab: Tab) -> Bool { listed.contains { $0 === tab } }
            var list = space.tabs.filter { !isPane($0) }
            list.insert(contentsOf: listed, at: space.tabs[..<at].filter { !isPane($0) }.count)
            for tab in listed { tab.groupID = home.groupID }
            space.tabs = list
            model.pruneGroups()
            model.groupsDidChange()
            return
        }
        let indices = listed.compactMap { space.tabs.firstIndex(of: $0) }
        // Already together and in reading order.
        guard let low = indices.min(), indices != Array(low..<(low + listed.count)) else { return }
        func isPane(_ tab: Tab) -> Bool { listed.contains { $0 === tab } }
        var list = space.tabs.filter { !isPane($0) }
        list.insert(contentsOf: listed, at: space.tabs[..<low].filter { !isPane($0) }.count)
        space.tabs = list
        model.structureDidChange()
    }

    /// `tab` was dragged on its own along a tab strip (Horizontal): the split's other unpinned
    /// panes follow it there, in reading order, so the split stays one unit in the list (and its
    /// band in the strip) while the page stays split.
    ///
    /// Also when a pane joined or left a tab group by itself (a menu, an older session): the sidebar shows a split
    /// as one row only while its panes are in one list, so the others go along (`rejoin`).
    func keepTogether(_ tab: Tab) {
        let space = model.currentSpace
        guard let group = group(for: tab), tab.kind == .normal, space.tabs.contains(tab) else { return }
        let panes = group.tabs.filter { $0 === tab || ($0.kind == .normal && space.tabs.contains($0)) }
        guard panes.count > 1 else { return }
        func isPartner(_ other: Tab) -> Bool { other !== tab && panes.contains { $0 === other } }
        var list = space.tabs.filter { !isPartner($0) }
        guard let at = list.firstIndex(of: tab) else { return }
        list.remove(at: at)
        list.insert(contentsOf: panes, at: at)
        let regrouped = panes.contains { $0.groupID != tab.groupID }
        guard regrouped || !list.elementsEqual(space.tabs, by: { $0 === $1 }) else { return }
        for pane in panes { pane.groupID = tab.groupID }
        space.tabs = list
        if regrouped { model.pruneGroups() }
        model.structureDidChange()
    }

    private func noteHome(of group: SplitGroup) {
        if let pane = group.tabs.first(where: { $0.kind == .normal && model.currentSpace.tabs.contains($0) }) { homes[group.id] = .some(pane.groupID) }
    }

    /// Splits of the current space whose unpinned panes are in different tab groups come together again, where the
    /// pane that moved is now (not known: the pane in front, else the first).
    private func rejoin() {
        guard !isArranging else { return }
        isArranging = true
        defer { isArranging = false }
        homes = homes.filter { id, _ in groups.contains { $0.id == id } }
        for group in groups {
            let panes = group.tabs.filter { $0.kind == .normal && model.currentSpace.tabs.contains($0) }
            guard panes.count > 1, !panes.contains(where: { model.group(for: $0)?.agentClient != nil }) else { continue }
            if panes.contains(where: { $0.groupID != panes[0].groupID }) {
                let mover = homes[group.id].flatMap { home in panes.first { $0.groupID != home } }
                    ?? panes.first { $0 === model.selectedTab } ?? panes[0]
                keepTogether(mover)
            }
            noteHome(of: group)
        }
    }

    // MARK: Ending and changing splits

    /// Ends a split; the focused tab stays selected on its own.
    func endSplit(_ group: SplitGroup) {
        model.undoNote("Close Split View")
        if group === visible { crossfadePage() }
        remove(group)
        changed()
    }

    /// The page area crossfades from the panes to what follows.
    private func crossfadePage() {
        guard controller.window?.isVisible == true, !controller.isClosing else { return }
        Motion.crossfade(controller.webContainer.layer, duration: Motion.Duration.medium)
    }

    func endAll() {
        guard !groups.isEmpty else { return }
        for group in groups { remove(group) }
        changed()
    }

    private func remove(_ group: SplitGroup) {
        groups.removeAll { $0 === group }
        for tab in group.tabs { tab.keepAlive = false }
    }

    /// Takes `tab` out of `group` without a redraw; a group left with one pane ends.
    private func take(_ tab: Tab, outOf group: SplitGroup) {
        group.remove(tab)
        tab.keepAlive = false
        if group.count < 2 { remove(group) }
    }

    /// Takes a pane out of its split (its handle dragged off the panes, Remove from Split View):
    /// the tab stays open on its own and the rest of the split keeps the focus.
    func detach(_ tab: Tab) {
        guard let group = group(for: tab) else { return }
        model.undoNote("Remove from Split View")
        let wasSelected = tab === model.selectedTab
        let next = group.neighbor(of: tab)
        if group === visible { crossfadePage() }
        take(tab, outOf: group)
        if wasSelected, let next, model.allTabs.contains(next) { model.select(next) }
        updateKeepAlive()
        changed()
    }

    /// Re-arranges a split in a ready-made layout.
    func arrange(_ group: SplitGroup, _ layout: SplitLayout) {
        guard groups.contains(where: { $0 === group }), group.layout != layout || group.count > 2 else { return }
        model.undoNote("Arrange Split View")
        if group === visible { crossfadePage() }
        group.arrange(layout)
        changed()
    }

    /// Moves a pane to `edge` of another pane of the same split.
    func movePane(_ tab: Tab, beside target: Tab, edge: SplitEdge) {
        guard let group = group(for: tab), group.contains(target) else { return }
        model.undoNote("Arrange Split View")
        if group === visible { crossfadePage() }
        guard group.move(tab, beside: target, edge: edge) else { return }
        if group === visible { model.select(tab) }
        placeAdjacent(group.tabs)
        changed()
    }

    /// Two panes of one split trade places.
    func swapPanes(_ a: Tab, _ b: Tab) {
        guard let group = group(for: a), group.contains(b) else { return }
        model.undoNote("Arrange Split View")
        if group === visible { crossfadePage() }
        group.swap(a, b)
        placeAdjacent(group.tabs)
        changed()
    }

    /// Moves `tab`'s pane to `index` of its split's reading order (a pill dragged along the
    /// Vertical sidebar's split row): the pages slide to their new places.
    func reorder(_ tab: Tab, to index: Int) {
        guard let group = group(for: tab) else { return }
        let shown = group === visible && controller.webContainer.pageView === view && view.window != nil
        let before = shown ? view.paneFramesByTab : [:]
        model.undoNote("Arrange Split View")
        guard group.reorder(tab, to: index) else { return }
        placeAdjacent(group.tabs)
        changed()
        if shown { view.animateRearrange(from: before, raising: tab) }
    }

    /// Reverses a split's panes (Swap Tab Positions).
    func reverse(_ group: SplitGroup) {
        model.undoNote("Arrange Split View")
        group.reverse()
        placeAdjacent(group.tabs)
        changed()
    }

    /// Re-shows the page area and lets the chrome redraw its tab rows.
    func changed() {
        model.undo.markDirty()
        saveRecords()
        controller.showSelectedTab()
        view.reloadIfShown()
        for tab in visible?.tabs ?? [] { (tab.webView as? ChromiumWebView)?.refreshFrameSettings() }
        controller.chrome?.sharedFeaturesDidChange(.split)
    }

    /// A divider moved: the new sizes go into the session.
    func sizesChanged() { saveRecords() }

    /// The window's splits as the session keeps them (`WindowRecord.splits`); a save is asked
    /// for only when they changed.
    private func saveRecords() {
        let records = groups.map(\.record)
        guard records != model.splitRecords else { return }
        model.splitRecords = records
        if !model.isPrivate { SessionStore.shared.setNeedsSave() }
    }

    /// The window's saved splits come back (a restored session), without a redraw: the
    /// window shows its selected tab right after.
    func restore(_ records: [SplitRecord]) {
        for record in records {
            guard let group = SplitGroup(record: record, lookup: { self.model.tab(id: $0) }),
                  group.tabs.allSatisfy({ self.group(for: $0) == nil }),
                  Set(group.tabs.compactMap { model.space(of: $0).map(ObjectIdentifier.init) }).count <= 1 else { continue }
            groups.append(group)
        }
        saveRecords()
        guard !groups.isEmpty else { return }
        updateKeepAlive()
        controller.chrome?.sharedFeaturesDidChange(.split)
        // Saved apart (Kite up to December 2026 let that happen): together again once the window is up.
        DispatchQueue.main.async { [weak self] in self?.rejoin() }
    }

    /// The panes of the split on screen stay loaded (TabLifecycle spares `keepAlive`).
    func updateKeepAlive() {
        let visible = self.visible
        for group in groups {
            for tab in group.tabs { tab.keepAlive = group === visible }
        }
        view.focusChanged()
    }

    /// Takes closed tabs (gone from the model) and tabs that ended up in another space out of
    /// their split; a split left with one pane ends. Sleeping tabs stay in their split.
    /// Returns whether anything changed.
    @discardableResult
    func validate() -> Bool {
        guard !groups.isEmpty else { return false }
        var changed = false
        let all = Set(model.allTabs.map(ObjectIdentifier.init))
        for group in groups {
            let tabs = group.tabs
            let gone = tabs.filter { !all.contains(ObjectIdentifier($0)) }
            let home = tabs.first { all.contains(ObjectIdentifier($0)) }.flatMap { model.space(of: $0) }
            let strays = tabs.filter { all.contains(ObjectIdentifier($0)) && model.space(of: $0) !== home }
            guard !gone.isEmpty || !strays.isEmpty else { continue }
            // The selected pane closed: a neighbor takes over (after the model picks its own).
            if let closed = gone.first(where: { $0.id == model.currentSpace.selectedTabID }),
               let next = group.neighbor(of: closed).flatMap({ all.contains(ObjectIdentifier($0)) ? $0 : nil })
                ?? tabs.first(where: { all.contains(ObjectIdentifier($0)) }) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.model.allTabs.contains(next) else { return }
                    self.model.select(next)
                }
            }
            for tab in gone + strays where groups.contains(where: { $0 === group }) { take(tab, outOf: group) }
            changed = true
        }
        if changed { self.changed() }
        rejoin()
        return changed
    }

    /// A pane of the visible split lost its web view (unloaded, its process
    /// ended): bring it back rather than show an empty pane.
    func paneUnloaded(_ tab: Tab) {
        guard let group = visible, group.contains(tab), !tab.isLive else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let selected = self.model.selectedTab, self.visible === group,
                  self.controller.webContainer.pageView === self.view, self.model.allTabs.contains(tab) else { return }
            self.view.configure(group, focused: selected)
        }
    }

    /// The page view for the selected tab, or nil when it is not in a split.
    func pageView(for tab: Tab) -> NSView? {
        guard let group = group(for: tab), group.tabs.allSatisfy({ model.allTabs.contains($0) }) else { return nil }
        view.configure(group, focused: tab)
        return view
    }

    /// Closes a tab in a split; a neighboring pane takes the focus. False if `tab` is in no split.
    @discardableResult
    func closeKeepingPartner(_ tab: Tab) -> Bool {
        guard let group = group(for: tab) else { return false }
        model.undoNote("Close Tab")
        let wasSelected = tab === model.selectedTab
        let next = group.neighbor(of: tab)
        if group === visible { crossfadePage() }
        take(tab, outOf: group)
        if wasSelected, let next { model.select(next) }
        model.close(tab)
        updateKeepAlive()
        changed()
        return true
    }

    // MARK: Opening pages beside the current one

    /// Where a new pane goes beside `tab`'s: across its longer side.
    private func edge(beside tab: Tab) -> SplitEdge {
        guard let frame = view.pane(for: tab)?.frame, frame.height > frame.width * 1.1 else { return .right }
        return .bottom
    }

    /// Shows `tab` (not in the visible split) beside the current page: a new pane of the
    /// visible split when it has room, else a new split of two.
    @discardableResult
    func showBeside(_ tab: Tab) -> Bool {
        guard let current = model.selectedTab, current !== tab else { return false }
        if let group = visible {
            guard !group.contains(tab) else { model.select(tab); return true }
            return add(tab, to: group, beside: current, edge: edge(beside: current))
        }
        makeSplit(current, tab, focus: tab)
        return true
    }

    /// Whether `tab` can be dropped onto `other` to show both together (`show(_:with:)`).
    func canShow(_ tab: Tab, with other: Tab) -> Bool {
        guard tab !== other, tab.agentClient == nil, other.agentClient == nil else { return false }
        guard let group = group(for: other) else { return true }
        return !group.contains(tab) && group.count < Self.maxPanes
    }

    /// A tab dropped onto another: it joins that one's split at the end, or both make a new split,
    /// the dropped tab on the right and focused.
    @discardableResult
    func show(_ tab: Tab, with other: Tab) -> Bool {
        guard canShow(tab, with: other), model.contains(tab), model.contains(other) else { return false }
        guard let group = group(for: other), let last = group.tabs.last else {
            makeSplit(other, tab, focus: tab)
            return true
        }
        return add(tab, to: group, beside: last, edge: edge(beside: last))
    }

    /// Opens a URL beside the current tab.
    func openBeside(_ url: URL) {
        guard let current = model.selectedTab, canAddPane else { controller.open(url, newTab: true); return }
        let after = visible?.tabs.last { model.currentSpace.tabs.contains($0) } ?? current
        let tab = model.newTab(url: url, select: false, after: after)
        showBeside(tab)
    }

    /// ⌥-click on a link in `tab`'s page: the link opens in a new pane beside it (Zen's
    /// `link-activation-method = alt`). The new tab takes over a page the Preloader loaded for
    /// the hovered link (`Tab.makeWebView`). False when it can't (the split is full, the
    /// setting is off): the click does what it did before.
    func openLink(_ url: URL, from tab: Tab) -> Bool {
        guard Self.optionClickSplits, model.allTabs.contains(tab), !model.isAgentTab(tab), tab.agentClient == nil else { return false }
        let existing = group(for: tab)
        if let existing, existing.count >= Self.maxPanes { return false }
        if tab !== model.selectedTab, existing == nil || existing !== visible { return false }
        let after = existing?.tabs.last { model.currentSpace.tabs.contains($0) } ?? tab
        let opened = model.newTab(url: url, select: false, after: after)
        if let existing {
            return add(opened, to: existing, beside: tab, edge: edge(beside: tab))
        }
        makeSplit(tab, opened, focus: opened)
        return group(for: opened) != nil
    }

    /// Settings: ⌥-click opens links in split view (else it downloads them, as Safari does).
    static let optionClickKey = "optionClickOpensLinksInSplitView"
    static var optionClickSplits: Bool {
        UserDefaults.standard.object(forKey: optionClickKey) == nil || UserDefaults.standard.bool(forKey: optionClickKey)
    }

    // MARK: Dropping tabs on the page

    /// Where a tab dragged over the page area would go. `point` is in `view`'s coordinates;
    /// `area` (in the same coordinates) is the page area when no split is on screen.
    func dropTarget(for tab: Tab, at point: NSPoint, in view: NSView, area: NSRect) -> SplitDropTarget? {
        guard let selected = model.selectedTab, model.allTabs.contains(tab) else { return nil }
        if let group = visible, controller.webContainer.pageView === self.view, self.view.window != nil {
            let local = self.view.convert(point, from: view)
            guard let pane = self.view.pane(at: local), let paneTab = pane.tab, paneTab !== tab else { return nil }
            let member = group.contains(tab)
            guard member || group.count < Self.maxPanes else { return nil }
            let frame = pane.frame
            if member, frame.insetBy(dx: frame.width * 0.3, dy: frame.height * 0.3).contains(local) { return .swap(paneTab) }
            return .pane(paneTab, .nearest(to: local, in: frame))
        }
        guard tab !== selected, area.contains(point) else { return nil }
        return .page(.nearest(to: point, in: area))
    }

    /// The part of the page a drop target previews, in `view`'s coordinates.
    func previewFrame(for target: SplitDropTarget, in view: NSView, area: NSRect) -> NSRect? {
        let gutter = self.view.style.gutter
        switch target {
        case .page(let edge): return edge.half(of: area, gutter: gutter)
        case .pane(let tab, let edge):
            guard let pane = self.view.pane(for: tab) else { return nil }
            return self.view.convert(edge.half(of: pane.frame, gutter: gutter), to: view)
        case .swap(let tab):
            guard let pane = self.view.pane(for: tab) else { return nil }
            return self.view.convert(pane.frame, to: view)
        case .detach: return nil
        }
    }

    /// Applies a drop of `tab`. False if it does not apply.
    @discardableResult
    func drop(_ tab: Tab, on target: SplitDropTarget) -> Bool {
        guard model.allTabs.contains(tab) else { return false }
        switch target {
        case .page(let edge):
            guard let current = model.selectedTab, current !== tab else { return false }
            split(edge.isLeading ? [tab, current] : [current, tab], layout: edge.axis == .row ? .columns : .rows, focus: tab,
                  anchor: current)
            return group(for: tab) != nil
        case .pane(let paneTab, let edge):
            guard let group = group(for: paneTab) else { return false }
            if group.contains(tab) { movePane(tab, beside: paneTab, edge: edge); return true }
            return add(tab, to: group, beside: paneTab, edge: edge)
        case .swap(let paneTab):
            guard group(for: tab) != nil, group(for: tab) === group(for: paneTab) else { return false }
            swapPanes(tab, paneTab)
            return true
        case .detach:
            guard group(for: tab) != nil else { return false }
            detach(tab)
            return true
        }
    }

    /// A tab dropped on the page area: split with the current tab on that side.
    @discardableResult
    func drop(_ tab: Tab, leftSide: Bool) -> Bool { drop(tab, on: .page(leftSide ? .left : .right)) }

    /// Releases the panes (window closing). The window's record keeps its splits.
    func tearDown() {
        for group in groups { for tab in group.tabs { tab.keepAlive = false } }
        groups = []
    }

    // MARK: Menus

    /// Layout and pane commands for `tab`'s split (context menus, a pane's handle).
    func arrangeItems(for tab: Tab, in group: SplitGroup) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        for layout in SplitLayout.allCases where layout != .grid || group.count > 2 {
            let item = ClosureMenuItem(layout.title) { [weak self] in
                guard let self, self.group(for: tab) === group else { return }
                self.arrange(group, layout)
            }
            item.state = group.layout == layout ? .on : .off
            item.image = NSImage(systemSymbolName: layout.symbol, accessibilityDescription: nil)
            items.append(item)
        }
        if group.count > 2 {
            items.append(.separator())
            items.append(ClosureMenuItem("Remove from Split View") { [weak self] in
                guard let self, self.group(for: tab) === group else { return }
                self.detach(tab)
            })
        }
        return items
    }

    /// The menu of a pane's handle (a click on it).
    func paneMenu(for tab: Tab) -> NSMenu? {
        guard let group = group(for: tab) else { return nil }
        let menu = NSMenu()
        arrangeItems(for: tab, in: group).forEach(menu.addItem)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Close Tab") { [weak self] in
            guard let self, self.model.allTabs.contains(tab) else { return }
            if !self.closeKeepingPartner(tab) { self.model.close(tab) }
        })
        menu.addItem(ClosureMenuItem("Unsplit Tabs") { [weak self] in
            guard let self, let group = self.group(for: tab) else { return }
            self.endSplit(group)
        })
        return menu
    }
}

/// Where a tab dragged over the page lands.
enum SplitDropTarget: Equatable {
    /// No split on screen: a split of the page and the tab, the tab on that side.
    case page(SplitEdge)
    /// Beside a pane of the split on screen.
    case pane(Tab, SplitEdge)
    /// In a pane's place, that pane in the dragged one's (panes of one split).
    case swap(Tab)
    /// Out of its split (a pane's handle dragged off the panes).
    case detach

    static func == (a: SplitDropTarget, b: SplitDropTarget) -> Bool {
        switch (a, b) {
        case (.page(let x), .page(let y)): x == y
        case (.pane(let s, let x), .pane(let t, let y)): s === t && x == y
        case (.swap(let s), .swap(let t)): s === t
        case (.detach, .detach): true
        default: false
        }
    }
}

// MARK: - Page view

/// The page area of a split: one rounded pane per tab, gutters between them that drag to
/// resize (double-click evens them out), and on the pane under the pointer a handle that
/// drags the pane elsewhere in the split or out of it (a click opens the pane's menu).
/// Styled by the chrome's `sharedStyle`.
final class SplitPageView: NSView {
    /// Weak: this view can outlive the window's manager for a moment and is
    /// reached from an event monitor.
    private weak var manager: SplitManager?
    private(set) weak var group: SplitGroup?
    private var panes: [SplitPane] = []
    private var dividers: [SplitDivider] = []
    private let handle = SplitPaneHandle()
    private let preview = CALayer()
    private var monitor: Any?
    private(set) var style = SharedStyle.neutral
    /// The pane under the pointer (its handle shows).
    private weak var hoveredPane: SplitPane?
    /// A pane being dragged by its handle, and where it would land.
    private weak var draggedPane: SplitPane?
    private(set) var dragTarget: SplitDropTarget?

    init(manager: SplitManager) {
        self.manager = manager
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        handle.isHidden = true
        handle.onDragBegan = { [unowned self] in self.beginPaneDrag() }
        handle.onDragMoved = { [unowned self] point in self.paneDragMoved(to: point) }
        handle.onDragEnded = { [unowned self] point in self.paneDragEnded(at: point) }
        handle.onClick = { [unowned self] in self.showPaneMenu() }
        addSubview(handle)
        preview.cornerCurve = .continuous
        preview.borderWidth = 2
        preview.opacity = 0
        preview.zPosition = 10
        layer?.addSublayer(preview)
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = style.gutterColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            preview.backgroundColor = style.focusRing.withAlphaComponent(min(0.22, style.focusRing.alphaComponent * 0.4)).cgColor
            preview.borderColor = style.focusRing.cgColor
        }
    }

    /// Re-reads the chrome's style (interface switch, Arc appearance change).
    func applyStyle() {
        style = manager?.controller.chrome?.sharedStyle ?? .neutral
        for pane in panes { pane.style = style }
        for divider in dividers { divider.grip = style.grip; divider.gripSize = style.splitGripSize }
        handle.style = style
        preview.cornerRadius = style.paneRadius
        needsDisplay = true
        needsLayout = true
    }

    /// Puts each tab's web view in its pane, creating it if the tab slept.
    func configure(_ group: SplitGroup, focused: Tab) {
        self.group = group
        let tabs = group.tabs
        while panes.count < tabs.count {
            let pane = SplitPane()
            pane.style = style
            pane.onHover = { [weak self, weak pane] inside in self?.paneHovered(pane, inside: inside) }
            addSubview(pane, positioned: .below, relativeTo: dividers.first ?? handle)
            panes.append(pane)
        }
        while panes.count > tabs.count { panes.removeLast().removeFromSuperview() }
        for (pane, tab) in zip(panes, tabs) {
            pane.tab = tab
            pane.setPage(tab.makeWebView())
            pane.isFocused = tab === focused
        }
        needsLayout = true
    }

    /// The split on screen changed shape (a pane moved, the layout changed): panes and gutters follow.
    func reloadIfShown() {
        guard let group, window != nil, manager?.visible === group, let selected = manager?.model.selectedTab else { return }
        if panes.map(\.tab).elementsEqual(group.tabs, by: { $0 === $1 }) {
            needsLayout = true
        } else {
            configure(group, focused: selected)
        }
    }

    /// A split just opened around `kept` (the page that was on screen): the other
    /// panes fade and scale in; `kept` simply takes its place.
    func animateOpen(keeping kept: Tab) {
        guard window != nil, manager?.controller.isClosing == false, panes.contains(where: { $0.tab === kept }) else { return }
        layoutSubtreeIfNeeded()
        for pane in panes where pane.tab !== kept {
            if let layer = pane.layer { Motion.appear(pane, from: Motion.scale(0.96, of: layer), duration: Motion.Duration.long) }
        }
    }

    /// A pane joined the split on screen: it fades and scales in.
    func animateAppear(_ tab: Tab) {
        guard window != nil, manager?.controller.isClosing == false, let pane = pane(for: tab) else { return }
        layoutSubtreeIfNeeded()
        if let layer = pane.layer { Motion.appear(pane, from: Motion.scale(0.96, of: layer), duration: Motion.Duration.long) }
    }

    /// Each pane's frame by its tab (before a rearrangement).
    var paneFramesByTab: [ObjectIdentifier: NSRect] {
        var frames: [ObjectIdentifier: NSRect] = [:]
        for pane in panes { if let tab = pane.tab { frames[ObjectIdentifier(tab)] = pane.frame } }
        return frames
    }

    /// The panes were rearranged: each page slides (and scales) from where it was to its new
    /// place, a transform only, so the pages lay out once at their final size. Reduce Motion:
    /// a crossfade.
    func animateRearrange(from before: [ObjectIdentifier: NSRect], raising moved: Tab? = nil) {
        guard window != nil, manager?.controller.isClosing == false else { return }
        layoutSubtreeIfNeeded()
        guard !Motion.reduceMotion else { Motion.crossfade(layer, duration: Motion.Duration.medium); return }
        for pane in panes {
            guard let tab = pane.tab, let old = before[ObjectIdentifier(tab)], old != pane.frame, !pane.frame.isEmpty,
                  let layer = pane.layer else { continue }
            let move = Motion.basic("transform", duration: Self.rearrangeDuration)
            move.fromValue = NSValue(caTransform3D: Motion.transform(from: pane.frame, onto: old, anchor: layer.anchorPoint))
            move.toValue = NSValue(caTransform3D: layer.transform)
            layer.add(move, forKey: "kite.rearrange")
            // The page that was moved passes over the others.
            guard tab === moved else { continue }
            layer.zPosition = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.scaled(Self.rearrangeDuration)) { [weak layer] in
                layer?.zPosition = 0
            }
        }
    }

    static let rearrangeDuration: TimeInterval = 0.26

    func focusChanged() {
        let selected = manager?.model.selectedTab
        for pane in panes { pane.isFocused = pane.tab === selected }
    }

    // MARK: Layout

    /// A gutter between two children of a row or column.
    struct Gutter {
        let node: SplitNode
        /// The child before the gutter.
        let index: Int
        let frame: NSRect
        /// The extent the two children share (along the node's axis), gutter included.
        let span: ClosedRange<CGFloat>
    }

    /// Pane frames (by tab) and gutters of a split tree laid out in `area`.
    static func frames(for root: SplitNode, in area: NSRect, gutter: CGFloat) -> (panes: [ObjectIdentifier: NSRect], gutters: [Gutter]) {
        var panes: [ObjectIdentifier: NSRect] = [:]
        var gutters: [Gutter] = []
        func place(_ node: SplitNode, in rect: NSRect) {
            if let tab = node.tab { panes[ObjectIdentifier(tab)] = rect.integral; return }
            let row = node.axis == .row
            let count = node.children.count
            let length = row ? rect.width : rect.height
            let usable = max(0, length - gutter * CGFloat(count - 1))
            let start = row ? rect.minX : rect.minY
            var position = start
            var childRects: [NSRect] = []
            for (index, child) in node.children.enumerated() {
                let end = index == count - 1 ? start + length : (position + usable * child.size).rounded()
                let extent = max(0, end - position)
                childRects.append(row ? NSRect(x: position, y: rect.minY, width: extent, height: rect.height)
                                      : NSRect(x: rect.minX, y: position, width: rect.width, height: extent))
                position = end + gutter
            }
            for (index, child) in node.children.enumerated() {
                place(child, in: childRects[index])
                guard index < count - 1 else { continue }
                let a = childRects[index], b = childRects[index + 1]
                let frame = row ? NSRect(x: a.maxX, y: rect.minY, width: gutter, height: rect.height)
                                : NSRect(x: rect.minX, y: a.maxY, width: rect.width, height: gutter)
                gutters.append(Gutter(node: node, index: index, frame: frame,
                                      span: row ? a.minX...b.maxX : a.minY...b.maxY))
            }
        }
        place(root, in: area)
        return (panes, gutters)
    }

    private var gutters: [Gutter] = []

    override func layout() {
        super.layout()
        guard let group else { return }
        let area = bounds.insetBy(dx: style.splitPadding, dy: style.splitPadding)
        let (frames, gutters) = Self.frames(for: group.root, in: area, gutter: style.gutter)
        self.gutters = gutters
        for pane in panes { pane.frame = pane.tab.flatMap { frames[ObjectIdentifier($0)] } ?? .zero }
        while dividers.count < gutters.count {
            let divider = SplitDivider()
            divider.grip = style.grip
            divider.gripSize = style.splitGripSize
            divider.onDrag = { [unowned self, unowned divider] point in self.dragDivider(divider, to: point) }
            divider.onReset = { [unowned self, unowned divider] in self.resetDivider(divider) }
            divider.onEnd = { [weak self] in self?.manager?.sizesChanged() }
            addSubview(divider, positioned: .below, relativeTo: handle)
            dividers.append(divider)
        }
        for (index, divider) in dividers.enumerated() {
            guard index < gutters.count else { divider.isHidden = true; continue }
            var frame = gutters[index].frame
            // The outer gutters reach the view's edges (the padding is part of their drag target).
            if gutters[index].node === group.root {
                if gutters[index].node.axis == .row { frame.origin.y = 0; frame.size.height = bounds.height }
                else { frame.origin.x = 0; frame.size.width = bounds.width }
            }
            divider.isHidden = false
            divider.axis = gutters[index].node.axis
            divider.gutterIndex = index
            divider.frame = frame
        }
        placeHandle()
    }

    private func dragDivider(_ divider: SplitDivider, to windowPoint: NSPoint) {
        guard gutters.indices.contains(divider.gutterIndex) else { return }
        let gutter = gutters[divider.gutterIndex]
        let node = gutter.node
        guard node.children.indices.contains(gutter.index + 1) else { return }
        let local = convert(windowPoint, from: nil)
        let row = node.axis == .row
        let a = node.children[gutter.index], b = node.children[gutter.index + 1]
        let shared = a.size + b.size
        let length = gutter.span.upperBound - gutter.span.lowerBound - style.gutter
        guard length > 1 else { return }
        // Each pane keeps at least 120 pt (or a tenth of the pair).
        let minimum = min(120, length * 0.45)
        let first = min(max((row ? local.x : local.y) - gutter.span.lowerBound - style.gutter / 2, minimum), length - minimum)
        a.size = shared * first / length
        b.size = shared - a.size
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func resetDivider(_ divider: SplitDivider) {
        guard gutters.indices.contains(divider.gutterIndex) else { return }
        let gutter = gutters[divider.gutterIndex]
        let node = gutter.node
        guard node.children.indices.contains(gutter.index + 1) else { return }
        let a = node.children[gutter.index], b = node.children[gutter.index + 1]
        let shared = a.size + b.size
        a.size = shared / 2
        b.size = shared / 2
        needsLayout = true
        manager?.sizesChanged()
    }

    // A click in another pane focuses it (selects its tab) and still reaches the page.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.focusPane(for: event) }
                return event
            }
        } else if window == nil, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
            hoveredPane = nil
            handle.isHidden = true
        }
    }

    private func focusPane(for event: NSEvent) {
        guard event.window === window, let window, let model = manager?.model else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), window.contentView?.hitTest(event.locationInWindow).map({ $0.isDescendant(of: self) }) == true,
              let pane = pane(at: point), let tab = pane.tab, tab !== model.selectedTab else { return }
        model.select(tab)
    }

    /// The pane showing `tab` (tests, focus ring).
    func pane(for tab: Tab) -> SplitPane? { panes.first { $0.tab === tab } }

    /// The pane at a point of this view.
    func pane(at point: NSPoint) -> SplitPane? { panes.first { $0.frame.contains(point) } }

    /// Pane frames in this view (tests, shots).
    var paneFrames: [NSRect] { panes.map(\.frame) }
    var visibleDividers: [SplitDivider] { dividers.filter { !$0.isHidden } }

    // MARK: Pane handle

    private func paneHovered(_ pane: SplitPane?, inside: Bool) {
        guard draggedPane == nil else { return }
        if inside { hoveredPane = pane } else if hoveredPane === pane { hoveredPane = nil }
        placeHandle()
    }

    private func placeHandle() {
        let pane = draggedPane ?? hoveredPane
        guard let pane, panes.contains(where: { $0 === pane }), pane.frame.width > 80, pane.frame.height > 60 else {
            handle.isHidden = true
            return
        }
        let size = SplitPaneHandle.size
        handle.frame = NSRect(x: round(pane.frame.midX - size.width / 2), y: pane.frame.minY + 4,
                              width: size.width, height: size.height)
        handle.isHidden = false
    }

    /// Shows the handle on `tab`'s pane as if the pointer were there (shots, tests).
    func showHandle(on tab: Tab) {
        hoveredPane = pane(for: tab)
        placeHandle()
    }

    var isHandleShown: Bool { !handle.isHidden }

    /// Layers drawn over the pages, with frames in this view (shots).
    var overlayLayers: [CALayer] {
        var layers: [CALayer] = []
        if preview.opacity > 0 { layers.append(preview) }
        if !handle.isHidden, let layer = handle.layer { layers.append(layer) }
        return layers
    }

    private func showPaneMenu() {
        guard let tab = (hoveredPane ?? draggedPane)?.tab, let menu = manager?.paneMenu(for: tab) else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: handle.bounds.minX, y: handle.bounds.maxY + 4), in: handle)
    }

    private func beginPaneDrag() {
        guard let pane = hoveredPane, let tab = pane.tab else { return }
        draggedPane = pane
        if tab !== manager?.model.selectedTab { manager?.model.select(tab) }
        pane.alphaValue = 0.6
    }

    private func paneDragMoved(to windowPoint: NSPoint) {
        guard let pane = draggedPane, let tab = pane.tab, let manager else { return }
        let point = convert(windowPoint, from: nil)
        let target = bounds.contains(point) ? manager.dropTarget(for: tab, at: point, in: self, area: bounds) : .detach
        setDragTarget(target)
        pane.alphaValue = target == .detach ? 0.3 : 0.6
    }

    /// Shows where a dragged pane would land (also for tests and shots).
    func setDragTarget(_ target: SplitDropTarget?) {
        guard target != dragTarget else { return }
        dragTarget = target
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.reduceMotion ? 0 : Motion.Duration.short)
        if let target, let frame = manager?.previewFrame(for: target, in: self, area: bounds) {
            preview.frame = frame
            preview.opacity = 1
        } else {
            preview.opacity = 0
        }
        CATransaction.commit()
    }

    private func paneDragEnded(at windowPoint: NSPoint) {
        paneDragMoved(to: windowPoint)
        let target = dragTarget
        let tab = draggedPane?.tab
        draggedPane?.alphaValue = 1
        draggedPane = nil
        setDragTarget(nil)
        if let tab, let target { manager?.drop(tab, on: target) }
        placeHandle()
    }
}

/// One split pane: a rounded, clipped card holding a web view; the focused one is ringed.
final class SplitPane: NSView {
    weak var tab: Tab?
    private weak var page: NSView?
    var isFocused = false { didSet { if isFocused != oldValue { needsDisplay = true } } }
    var style = SharedStyle.neutral { didSet { needsDisplay = true } }
    /// The pointer came in (true) or left (false).
    var onHover: ((Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    func setPage(_ view: NSView) {
        if page === view, view.superview === self { return }
        page?.removeFromSuperview()
        page = view
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    override func layout() {
        super.layout()
        if let page, page.superview === self { page.frame = bounds }
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = style.paneRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = style.pageBackground.cgColor
        layer.borderWidth = isFocused ? 1.5 : 0.5
        layer.borderColor = (isFocused ? style.focusRing : style.pageBorder).cgColor
    }
}

/// The gutter between split panes: resize cursor, a small grip on hover.
final class SplitDivider: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var onDrag: ((NSPoint) -> Void)?
    var onReset: (() -> Void)?
    var onEnd: (() -> Void)?
    var grip: NSColor = .tertiaryLabelColor { didSet { needsDisplay = true } }
    /// For a gutter between columns; turned for one between rows.
    var gripSize = NSSize(width: 3, height: 32) { didSet { needsLayout = true } }
    /// The axis of the panes it divides: `.row` (side by side) or `.column` (stacked).
    var axis: SplitNode.Axis = .row { didSet { if axis != oldValue { needsLayout = true; window?.invalidateCursorRects(for: self) } } }
    /// Which of the page view's gutters it is.
    var gutterIndex = 0
    private let gripLayer = CALayer()
    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        gripLayer.actions = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
        layer?.addSublayer(gripLayer)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: axis == .row ? .resizeLeftRight : .resizeUpDown) }

    override func layout() {
        super.layout()
        let size = axis == .row ? gripSize : NSSize(width: gripSize.height, height: gripSize.width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gripLayer.cornerRadius = min(size.width, size.height) / 2
        gripLayer.frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                 width: size.width, height: size.height)
        CATransaction.commit()
    }

    override func updateLayer() {
        gripLayer.backgroundColor = grip.cgColor
        gripLayer.opacity = hovered || pressed ? 1 : 0
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        pressed = true
    }
    override func mouseDragged(with event: NSEvent) { onDrag?(event.locationInWindow) }
    override func mouseUp(with event: NSEvent) {
        if pressed { onEnd?() }
        pressed = false
    }
}

/// The small handle at the top of the pane under the pointer: drag it to move the pane (onto
/// another pane's edge, or onto a pane's middle to trade places) or off the panes to take it
/// out of the split; click it for the pane's menu.
final class SplitPaneHandle: NSView {
    static let size = NSSize(width: 44, height: 16)
    var style = SharedStyle.neutral { didSet { needsDisplay = true } }
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: ((NSPoint) -> Void)?
    var onClick: (() -> Void)?
    private let plate = CALayer()
    private let grip = CALayer()
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var start: NSPoint?
    private var dragging = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for sublayer in [plate, grip] {
            sublayer.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
            layer?.addSublayer(sublayer)
        }
        plate.cornerCurve = .continuous
        plate.shadowOpacity = 1
        plate.shadowRadius = 3
        plate.shadowOffset = CGSize(width: 0, height: 1)
        toolTip = "Move Pane"
        setAccessibilityRole(.button)
        setAccessibilityLabel("Move Pane")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: dragging ? .closedHand : .openHand) }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let plateSize = NSSize(width: 36, height: 12)
        plate.frame = CGRect(x: (bounds.width - plateSize.width) / 2, y: (bounds.height - plateSize.height) / 2,
                             width: plateSize.width, height: plateSize.height)
        plate.cornerRadius = plateSize.height / 2
        plate.shadowPath = CGPath(roundedRect: plate.bounds, cornerWidth: plate.cornerRadius, cornerHeight: plate.cornerRadius, transform: nil)
        grip.frame = CGRect(x: bounds.midX - 8, y: bounds.midY - 1.25, width: 16, height: 2.5)
        grip.cornerRadius = 1.25
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            plate.backgroundColor = style.peekButton.cgColor
            plate.shadowColor = NSColor(white: 0, alpha: hovered || dragging ? 0.28 : 0.18).cgColor
            grip.backgroundColor = style.peekButtonGlyph.withAlphaComponent(
                style.peekButtonGlyph.alphaComponent * (hovered || dragging ? 1 : 0.6)).cgColor
        }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) {
        start = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = event.locationInWindow
        if !dragging {
            guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
            dragging = true
            NSCursor.closedHand.push()
            needsDisplay = true
            onDragBegan?()
        }
        onDragMoved?(point)
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        guard dragging else {
            if start != nil { onClick?() }
            return
        }
        dragging = false
        NSCursor.pop()
        needsDisplay = true
        onDragEnded?(event.locationInWindow)
    }
}
