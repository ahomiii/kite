import AppKit

// Dragging a split view in the Vertical sidebar (after Ardia's split row):
// - the row dragged up or down (or with ⌥ held) carries the whole split: every pane moves
//   together, in order, to wherever a tab can go but the favorites (Today, a group, Pinned, a
//   folder, another space), and the page stays split;
// - a pill dragged sideways stays in the row and trades places with the others: the panes swap
//   in the page too;
// - a pill pulled out of the row is that tab on its own: dropped in the list, it leaves the split.

extension NSPasteboard.PasteboardType {
    /// A split dragged by its sidebar row: the group's id (this window only).
    static let arcSplit = NSPasteboard.PasteboardType("local.kite.arc.split")
}

/// Over the row a tab is dragged onto: the split both would make. The panes already there are
/// covered lightly, the dragged tab's place at the end is marked like the drop on the page.
final class ArcSplitDropHint: ArcFlippedView {
    /// How many panes the row stands for now.
    var panes = 1 { didSet { needsLayout = true } }
    private let ring = CALayer(), slot = CALayer(), glyph = ArcIconLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for part in [ring, slot] {
            part.cornerCurve = .continuous
            layer?.addSublayer(part)
        }
        ring.cornerRadius = ArcMetrics.itemRadius
        ring.borderWidth = 1.5
        slot.cornerRadius = ArcMetrics.itemRadius - ArcSplitRowView.inset
        slot.addSublayer(glyph)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        glyph.setSymbol("rectangle.split.2x1", size: 13, weight: .medium, scale: window?.backingScaleFactor ?? 2)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.arcWithoutAnimation {
            ring.frame = bounds
            let inner = bounds.insetBy(dx: ArcSplitRowView.inset, dy: ArcSplitRowView.inset)
            let count = CGFloat(panes + 1), gaps = ArcSplitRowView.gap * CGFloat(panes)
            let width = max(0, (inner.width - gaps) / count)
            slot.frame = CGRect(x: inner.maxX - width, y: inner.minY, width: width, height: inner.height)
            glyph.frame = CGRect(x: (width - 18) / 2, y: (inner.height - 18) / 2, width: 18, height: 18)
        }
    }

    override func updateLayer() {
        ring.borderColor = NSColor.controlAccentColor.cgColor
        ring.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        slot.backgroundColor = NSColor.controlAccentColor.cgColor   // whole: the title under it ends there
        glyph.tint = NSColor.alternateSelectedControlTextColor.cgColor
    }
}

extension ArcChrome {
    /// Whether dropping `tab` on `other`'s row can show both side by side.
    func canSplit(_ tab: Tab, onto other: Tab) -> Bool { controller.splits.canShow(tab, with: other) }

    /// A split's row was picked up: its panes leave the list while it is dragged.
    func splitDragBegan(_ group: SplitGroup) {
        draggingSplit = group
        sidebar.setDragHidden(split: group)
    }

    /// A pill was pulled out of its split's row: the tab is dragged on its own and leaves the
    /// split if it is dropped in the list.
    func paneDragBegan(_ tab: Tab) {
        paneLeavingSplit = tab
        dragBegan(tab)
    }

    /// The split a drag carries (this window's).
    func splitGroup(id: UUID) -> SplitGroup? { splitGroups.first { $0.id == id } }

    /// Applies a sidebar drop of a whole split: its panes move together, in reading order. False
    /// where a split can't go (the favorites) or when it is gone.
    @discardableResult
    func moveSplit(_ group: SplitGroup, to target: ArcDropTarget) -> Bool {
        let tabs = group.tabs
        guard tabs.count >= 2, tabs.allSatisfy({ model.contains($0) }), splitGroups.contains(where: { $0 === group }) else { return false }
        switch target {
        case .favorites, .tab:
            return false
        case .pinned(let index):
            model.arcMoveTogetherToPinned(tabs, index: index)
        case .folder(let id, let index):
            guard let folder = model.currentSpace.folder(id: id) else { return false }
            model.arcMoveTogether(tabs, toFolder: folder, index: index)
        case .today(let index):
            model.arcMoveTogetherToToday(tabs, index: index)
        case .group(let id, let index):
            guard let tabGroup = model.group(id: id), model.liveGroups.contains(where: { $0 === tabGroup }) else { return false }
            model.arcMoveTogether(tabs, toGroup: tabGroup, index: index)
        }
        return true
    }

    /// A split dropped on a space icon in the bottom bar: every pane moves to that space, still split.
    @discardableResult
    func moveSplit(_ group: SplitGroup, toSpaceAt index: Int) -> Bool {
        let tabs = group.tabs
        guard model.spaces.indices.contains(index), tabs.allSatisfy({ model.contains($0) }),
              tabs.contains(where: { model.space(of: $0) !== model.spaces[index] || $0.kind != .normal }) else { return false }
        model.moveTogether(tabs, toSpaceAt: index)
        sidebar.showToast("Moved to \(model.spaces[index].name)")
        return true
    }
}

extension BrowserModel {
    private func contains(_ tabs: [Tab], _ tab: Tab) -> Bool { tabs.contains { $0 === tab } }

    /// `tabs` as Today tabs of the current space (pinned ones and favorites unpinned), where they are.
    private func makeToday(_ tabs: [Tab]) {
        let space = currentSpace
        for tab in tabs where !(tab.kind == .normal && space.tabs.contains(tab)) { move(tab, to: .tabs, index: space.tabs.count) }
    }

    /// `tabs` as pinned tabs of the current space, where they are.
    private func makePinned(_ tabs: [Tab]) {
        let space = currentSpace
        for tab in tabs where !(tab.kind == .pinned && space.pinned.contains(tab)) { move(tab, to: .pinned, index: .max) }
    }

    private func folderChildren(_ space: Space, excluding tabs: [Tab]) -> [UUID: [Tab]] {
        var map: [UUID: [Tab]] = [:]
        for folder in space.folders { map[folder.id] = space.children(of: folder, excluding: tabs) }
        return map
    }

    /// Moves `tabs` (a split's panes, in order) together to `index` of the current space's Today
    /// tabs counted without them, outside any group.
    func arcMoveTogetherToToday(_ tabs: [Tab], index: Int) {
        undoNote("Move Split View")
        makeToday(tabs)
        let space = currentSpace
        let grouped = tabs.contains { $0.groupID != nil }
        for tab in tabs { tab.groupID = nil }
        var list = space.tabs.filter { !contains(tabs, $0) }
        list.insert(contentsOf: tabs, at: max(0, min(index, list.count)))
        space.tabs = list
        if grouped { pruneGroups() }
        structureDidChange()
    }

    /// Files `tabs` together into `group` (current space) at `index` among its other tabs.
    func arcMoveTogether(_ tabs: [Tab], toGroup group: TabGroup, index: Int) {
        guard groups.contains(where: { $0 === group }) else { return }
        undoNote("Move Split View")
        makeToday(tabs)
        let space = currentSpace
        let members = space.tabs.filter { $0.groupID == group.id && $0.kind == .normal && !contains(tabs, $0) }
        var list = space.tabs.filter { !contains(tabs, $0) }
        let target: Int
        if members.isEmpty {
            // The group is the split alone: it stays where it is.
            target = space.tabs.prefix { $0 !== tabs[0] }.filter { !contains(tabs, $0) }.count
        } else if index < members.count, let i = list.firstIndex(of: members[max(0, index)]) {
            target = i
        } else {
            target = (list.lastIndex(of: members[members.count - 1]) ?? list.count - 1) + 1
        }
        for tab in tabs { tab.groupID = group.id }
        list.insert(contentsOf: tabs, at: max(0, min(target, list.count)))
        space.tabs = list
        pruneGroups()
        groupsDidChange()
    }

    /// Pins `tabs` together as top-level pinned tabs of the current space at `index` (an index into
    /// `pinnedItems(excluding: tabs)`).
    func arcMoveTogetherToPinned(_ tabs: [Tab], index: Int) {
        undoNote("Move Split View")
        let grouped = tabs.contains { $0.groupID != nil }
        makePinned(tabs)
        let space = currentSpace
        var items = space.pinnedItems(excluding: tabs)
        items.insert(contentsOf: tabs.map { ArcPinnedItem.tab($0) }, at: max(0, min(index, items.count)))
        space.applyPinnedLayout(items, children: folderChildren(space, excluding: tabs))
        if grouped { pruneGroups() }
        structureDidChange()
    }

    /// Files `tabs` together into `folder` (current space) at `index` among its children.
    func arcMoveTogether(_ tabs: [Tab], toFolder folder: PinnedFolder, index: Int) {
        let space = currentSpace
        guard space.folders.contains(where: { $0 === folder }) else { return }
        undoNote("Move Split View")
        let grouped = tabs.contains { $0.groupID != nil }
        makePinned(tabs)
        var map = folderChildren(space, excluding: tabs)
        var kids = map[folder.id] ?? []
        kids.insert(contentsOf: tabs, at: max(0, min(index, kids.count)))
        map[folder.id] = kids
        space.applyPinnedLayout(space.pinnedItems(excluding: tabs), children: map)
        if grouped { pruneGroups() }
        structureDidChange()
    }

    /// Moves `tabs` together to the top of another space's Today tabs, in order, with one
    /// change event: moved one by one, the split would see its panes in two spaces and end.
    func moveTogether(_ tabs: [Tab], toSpaceAt index: Int) {
        guard spaces.indices.contains(index) else { return }
        undoNote("Move Split View to Space")
        let wasSelected = tabs.contains { $0 === selectedTab }
        let target = spaces[index]
        for tab in tabs.reversed() {
            let source = space(of: tab)
            takeOverAgentTab(tab)
            detach(tab)
            tab.kind = .normal
            tab.homeURL = nil
            // Groups belong to one space: the tab leaves its group (an emptied group goes).
            tab.groupID = nil
            target.tabs.insert(tab, at: 0)
            if source !== target, source?.selectedTabID == tab.id { source?.selectedTabID = nil }
        }
        pruneGroups()
        structureDidChange()
        guard wasSelected, target !== currentSpace else { return }
        if let next = currentSpace.tabs.filter({ !contains(tabs, $0) }).max(by: { $0.lastActive < $1.lastActive }) {
            select(next)
        } else {
            currentSpace.selectedTabID = nil
            structureDidChange()
        }
    }
}
