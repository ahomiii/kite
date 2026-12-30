import AppKit

/// Scroll view of one space's list. A horizontal two-finger swipe is handed to
/// the sidebar (space switching) instead of scrolling.
final class ArcSpaceScrollView: NSScrollView {
    weak var sidebar: ArcSidebarView?
    private var gestureDecided = true
    private var gestureIsSwipe = false

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began || event.phase == .mayBegin {
            gestureDecided = false
            gestureIsSwipe = false
        }
        if !gestureDecided, event.phase != [] {
            let dx = abs(event.scrollingDeltaX), dy = abs(event.scrollingDeltaY)
            if dx == 0 && dy == 0 { if event.phase == .began { super.scrollWheel(with: event) }; return }
            gestureDecided = true
            if dx > dy, let sidebar, sidebar.beginSwipe(with: event) {
                gestureIsSwipe = true
                return
            }
        }
        if gestureIsSwipe { return }
        super.scrollWheel(with: event)
    }
}

/// Where a dragged tab (or URL) would land in the sidebar.
enum ArcDropTarget: Equatable {
    case favorites(Int)
    /// Index among the Pinned section's top-level items (tabs and folders).
    case pinned(Int)
    /// Index among a folder's tabs.
    case folder(UUID, Int)
    /// Index into the space's Today tabs, outside any group.
    case today(Int)
    /// Index among a tab group's tabs (Today).
    case group(UUID, Int)
    /// Onto another tab (its id): both show side by side, or the dragged one joins its split.
    case tab(UUID)
}

/// One space's part of the sidebar (it slides when switching spaces): the
/// space title, Pinned tabs and folders, the divider with "Clear",
/// "+ New Tab" and the Today tabs, in one scroll view.
final class ArcSpaceView: NSView {
    let space: Space
    unowned let chrome: ArcChrome
    let scrollView = ArcSpaceScrollView()
    private let document = ArcFlippedView()
    private let header: ArcSpaceHeader
    private let divider: ArcDividerRow
    private let newTabRow: ArcNewTabRow
    private var rows: [ObjectIdentifier: ArcTabRowView] = [:]
    private var folderRows: [UUID: ArcFolderRowView] = [:]
    private var splitRows: [UUID: ArcSplitRowView] = [:]
    private var groupRows: [UUID: ArcGroupHeaderView] = [:]
    private var containers: [UUID: ArcGroupContainerView] = [:]
    private var selectedID: UUID?
    /// Collapse state of each group at the last layout: a change animates (Brave's timing).
    private var knownCollapsed: [UUID: Bool] = [:]
    /// Rows of a group being collapsed: they slide under the chip, then hide.
    private var tucking: Set<ObjectIdentifier> = []

    /// Drag state: an empty slot opens where the dragged tab would land.
    private var gap: ArcDropTarget?
    private let dropHint = CALayer()
    /// The row a dragged tab would open beside. Meanwhile the open slot stays where it is, unmarked,
    /// so no row moves away from under the pointer.
    private weak var splitTarget: NSView?
    private let splitHint = ArcSplitDropHint()
    private var displayedPlan: Plan?
    var targetGroup: UUID? { displayedPlan?.dropGroup }
    /// Tabs being dragged: a tab, or every pane of a split dragged by its row.
    private var hiddenTabs: [Tab] = []
    private func isHidden(_ tab: Tab) -> Bool { hiddenTabs.contains { $0 === tab } }
    /// A group whose chip is being dragged: its header and tabs are hidden.
    private var hiddenGroup: UUID?

    private static var collapsed: Set<UUID> = []
    var isPinnedCollapsed: Bool { Self.collapsed.contains(space.id) }

    // Layout constants (document coordinates). The title is a 36 pt row on the
    // list's 41 pt pitch, like the tab rows under it.
    private let headerTop: CGFloat = 0
    private let headerHeight: CGFloat = ArcMetrics.rowHeight
    private let listTop: CGFloat = ArcMetrics.rowPitch
    private let childIndent: CGFloat = 15

    init(space: Space, chrome: ArcChrome) {
        self.space = space
        self.chrome = chrome
        header = ArcSpaceHeader(space: space, chrome: chrome)
        divider = ArcDividerRow(chrome: chrome)
        newTabRow = ArcNewTabRow(chrome: chrome)
        super.init(frame: .zero)
        wantsLayer = true
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .allowed
        scrollView.contentView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        document.wantsLayer = true
        dropHint.cornerRadius = ArcMetrics.itemRadius
        dropHint.cornerCurve = .continuous
        dropHint.borderWidth = 1
        dropHint.isHidden = true
        document.layer?.addSublayer(dropHint)
        scrollView.documentView = document
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(listScrolled),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        addSubview(scrollView)
        document.addSubview(header)
        document.addSubview(divider)
        document.addSubview(newTabRow)
        header.onToggleCollapse = { [unowned self] in self.toggleCollapsed() }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func setSidebar(_ sidebar: ArcSidebarView) { scrollView.sidebar = sidebar }

    // MARK: Edge fade

    /// Rows dissolve under the address bar and above the bottom bar, as the website's comparison table does
    /// beside Kite's column: the mask stays put while the list moves. Each edge fades in with the first points
    /// that go under it, so a list resting at its end is whole.
    static let fadeLength: CGFloat = 30
    private lazy var fade: CAGradientLayer = {
        let mask = CAGradientLayer()
        mask.startPoint = CGPoint(x: 0.5, y: 0)
        mask.endPoint = CGPoint(x: 0.5, y: 1)
        return mask
    }()
    /// How strong the fade is at the top and the bottom (0...1).
    private(set) var fadeStrength: (top: CGFloat, bottom: CGFloat) = (0, 0)

    private func updateFade() {
        let visible = scrollView.contentView.bounds, height = bounds.height, length = Self.fadeLength
        let fits = height <= 3 * length
        let top = fits ? 0 : max(0, min(1, visible.minY / length))
        let bottom = fits ? 0 : max(0, min(1, (document.frame.height - visible.maxY) / length))
        if (top, bottom) == fadeStrength, fade.bounds.size == bounds.size || top + bottom == 0 { return }
        fadeStrength = (top, bottom)
        CATransaction.arcWithoutAnimation {
            guard top + bottom > 0 else { layer?.mask = nil; return }   // no extra pass for a list that fits
            fade.frame = bounds
            // An eased ramp: a straight one shows where it starts.
            let ramp: [(at: CGFloat, alpha: CGFloat)] = [(0, 0), (0.25, 0.16), (0.5, 0.5), (0.75, 0.84), (1, 1)]
            let stops = ramp.map { (y: $0.at * length / height, alpha: 1 - top * (1 - $0.alpha)) }
                + ramp.reversed().map { (y: 1 - $0.at * length / height, alpha: 1 - bottom * (1 - $0.alpha)) }
            fade.locations = stops.map { NSNumber(value: Double($0.y)) }
            fade.colors = stops.map { CGColor(gray: 0, alpha: $0.alpha) }
            if layer?.mask !== fade { layer?.mask = fade }
        }
    }

    @objc private func listScrolled() {
        updateFade()
        // Giving rows up costs as much as filling them: that waits until the list rests, a very
        // long scroll aside.
        updateNearRows(letGo: true, keeping: 8)
        tidyAtRest()
        updateRowAppearances()
    }

    /// The list is being scrolled since this time (0: it rests).
    private var movedAt: TimeInterval = 0
    private static let rest: TimeInterval = 0.3

    /// Once nothing moved for a moment: the usual rows around the visible part, no others.
    private func tidyAtRest() {
        let isScheduled = movedAt > 0
        movedAt = ProcessInfo.processInfo.systemUptime
        if !isScheduled { checkRest(after: Self.rest) }
    }

    private func checkRest(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let left = self.movedAt + Self.rest - ProcessInfo.processInfo.systemUptime
                guard left <= 0.01 else { self.checkRest(after: left); return }
                self.movedAt = 0
                self.updateNearRows(letGo: true)
            }
        }
    }

    private func updateRowAppearances() {
        scrollView.sidebar?.updateLocalAppearance(fades: true)
    }

    /// Rows within a page of the visible part show their content, those `keeping` pages away let go of it.
    private func updateNearRows(letGo: Bool, keeping: CGFloat = 2) {
        let visible = scrollView.documentVisibleRect
        guard visible.height > 0 else { return }
        let near = visible.insetBy(dx: 0, dy: -visible.height), kept = visible.insetBy(dx: 0, dy: -keeping * visible.height)
        for row in rows.values where !row.isHidden {
            let frame = row.frame
            if frame.height > 0, frame.minY < near.maxY, frame.maxY > near.minY { row.setNear(true) }
            else if letGo, row.isNear, frame.minY >= kept.maxY || frame.maxY <= kept.minY { row.setNear(false) }
        }
    }

    func forEachSidebarRow(visibleOnly: Bool, _ apply: (NSView) -> Void) {
        let visible = scrollView.contentView.bounds
        for row in document.subviews where !visibleOnly || (!row.isHidden && visible.intersects(row.frame)) {
            apply(row)
        }
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil {
            forEachSidebarRow(visibleOnly: false) { $0.appearance = nil }
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    /// Ink of the tab, folder and split titles (private windows; nil: the neutral tokens).
    private var titleInk: NSColor?

    func setTitleInk(_ ink: NSColor?) {
        titleInk = ink
        folderRows.values.forEach { $0.titleInk = ink }
        rows.values.forEach { $0.titleInk = ink }
        splitRows.values.forEach { $0.titleInk = ink }
    }

    // MARK: Content

    /// Syncs rows with the space's tabs, folders and splits, reusing views.
    /// `animated`: rows slide to their new places, closed ones fade out and
    /// new ones fade in (Arc's list never jumps).
    func reload(layout: Bool = true, animated: Bool = false) {
        let animated = animated && window != nil && !bounds.isEmpty
        var keep: [ObjectIdentifier: ArcTabRowView] = [:]
        keep.reserveCapacity(space.pinned.count + space.tabs.count)
        var addedRows = false
        for tab in space.pinned + space.tabs {
            let key = ObjectIdentifier(tab)
            let row = rows[key] ?? {
                addedRows = true
                let row = ArcTabRowView(tab: tab, chrome: chrome)
                row.titleInk = titleInk
                // Under group chips: a collapsing group's tabs slide beneath its chip.
                document.addSubview(row, positioned: .below, relativeTo: nil)
                return row
            }()
            keep[key] = row
        }
        for (key, row) in rows where keep[key] == nil { retire(row, animated: animated) }
        rows = keep

        var keepFolders: [UUID: ArcFolderRowView] = [:]
        for folder in space.folders {
            let row = folderRows[folder.id] ?? {
                let row = ArcFolderRowView(folder: folder, chrome: chrome)
                row.titleInk = titleInk
                document.addSubview(row)
                return row
            }()
            row.updateIfNeeded()
            keepFolders[folder.id] = row
        }
        for (id, row) in folderRows where keepFolders[id] == nil { retire(row, animated: animated) }
        folderRows = keepFolders

        var keepSplits: [UUID: ArcSplitRowView] = [:]
        for group in mergedSplits() {
            let row = splitRows[group.id] ?? {
                let row = ArcSplitRowView(group: group, chrome: chrome)
                row.titleInk = titleInk
                document.addSubview(row)
                return row
            }()
            row.hiddenTabs = hiddenTabs
            row.update(nil)
            keepSplits[group.id] = row
        }
        for (id, row) in splitRows where keepSplits[id] == nil {
            // A row whose drag is under way stays (hidden) until the drag ends: it is the drag's source.
            if row.isDragSource { keepSplits[id] = row; continue }
            retire(row, animated: animated)
        }
        splitRows = keepSplits

        var keepGroups: [UUID: ArcGroupHeaderView] = [:]
        var keepContainers: [UUID: ArcGroupContainerView] = [:]
        let shownGroups = groupsShown()
        var groupCounts: [UUID: Int] = [:]
        if !shownGroups.isEmpty {
            for tab in space.tabs { if let id = tab.groupID { groupCounts[id, default: 0] += 1 } }
        }
        for group in shownGroups {
            let row = groupRows[group.id] ?? {
                let row = ArcGroupHeaderView(group: group, space: space, chrome: chrome)
                document.addSubview(row)
                return row
            }()
            row.updateIfNeeded(count: groupCounts[group.id] ?? 0)
            keepGroups[group.id] = row
            let container = containers[group.id] ?? {
                let container = ArcGroupContainerView(group: group)
                document.addSubview(container, positioned: .below, relativeTo: nil)
                return container
            }()
            container.update(group)
            keepContainers[group.id] = container
        }
        for (id, row) in groupRows where keepGroups[id] == nil { retire(row, animated: animated) }
        for (id, container) in containers where keepContainers[id] == nil { retire(container, animated: animated) }
        groupRows = keepGroups
        containers = keepContainers
        // New rows went to the back: the containers go behind them again.
        if addedRows {
            for container in containers.values {
                container.removeFromSuperview()
                document.addSubview(container, positioned: .below, relativeTo: nil)
            }
        }

        header.update()
        divider.canClear = !space.tabs.isEmpty
        updateSelection(relayout: false)
        if layout { layoutRows(animated: animated) }
    }

    /// A row whose tab, folder or split is gone: fades out where it is (the rows
    /// under it slide up over it), then leaves the view tree.
    private func retire(_ row: NSView, animated: Bool) {
        guard animated, !row.isHidden else { row.removeFromSuperview(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            row.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { row.removeFromSuperview() }
        })
    }

    /// Drops the rows of tabs, folders and splits that are gone, without
    /// building new ones (a hidden space: its rows must not keep closed tabs alive).
    func pruneRows() {
        let tabs = Set((space.pinned + space.tabs).map(ObjectIdentifier.init))
        for (key, row) in rows where !tabs.contains(key) {
            row.removeFromSuperview()
            rows[key] = nil
        }
        let folders = Set(space.folders.map(\.id))
        for (id, row) in folderRows where !folders.contains(id) {
            row.removeFromSuperview()
            folderRows[id] = nil
        }
        let groups = Set(chrome.splitGroups.map(\.id))
        for (id, row) in splitRows where !groups.contains(id) && !row.isDragSource {
            row.removeFromSuperview()
            splitRows[id] = nil
        }
        let tabGroups = Set(groupsShown().map(\.id))
        for (id, row) in groupRows where !tabGroups.contains(id) {
            row.removeFromSuperview()
            groupRows[id] = nil
            containers[id]?.removeFromSuperview()
            containers[id] = nil
        }
    }

    /// The group `tab` shows under in this space's list (nil: ungrouped).
    private func displayedGroup(_ tab: Tab) -> TabGroup? {
        guard tab.kind == .normal, let id = tab.groupID else { return nil }
        return chrome.model.group(id: id)
    }

    /// Tab groups of this space, in list order.
    private func groupsShown() -> [TabGroup] {
        var seen = Set<UUID>()
        return space.tabs.compactMap { tab in
            guard let group = displayedGroup(tab), seen.insert(group.id).inserted else { return nil }
            return group
        }
    }

    /// The Today list as items: ungrouped tabs and groups with their tabs. A
    /// group's tabs are contiguous (the model keeps them so); a stray run of a
    /// group seen before shows ungrouped.
    private func todayItems(_ today: [Tab]) -> [ArcTodayItem] {
        var items: [ArcTodayItem] = []
        items.reserveCapacity(today.count)
        var seen = Set<UUID>()
        // The group being read, added once its last tab is known.
        var group: TabGroup?
        var members: [Tab] = []
        func endGroup() {
            if let group { items.append(.group(group, members)) }
            group = nil
            members = []
        }
        for tab in today {
            if let group, tab.kind == .normal, tab.groupID == group.id {
                members.append(tab)
                continue
            }
            endGroup()
            if let next = displayedGroup(tab), seen.insert(next.id).inserted {
                group = next
                members.append(tab)
            } else {
                items.append(.tab(tab))
            }
        }
        endGroup()
        return items
    }

    /// Today tabs shown (without a dragged tab or dragged group).
    private func todayTabs() -> [Tab] {
        space.tabs.filter { !isHidden($0) && (hiddenGroup == nil || $0.groupID != hiddenGroup || $0.kind != .normal) }
    }

    func groupHeader(for group: TabGroup) -> ArcGroupHeaderView? { groupRows[group.id] }
    func container(for group: TabGroup) -> ArcGroupContainerView? { containers[group.id] }

    /// The list a tab shows in: Today (ungrouped or one group's) or Pinned (top level or one folder's).
    private enum ListKey: Equatable {
        case today(group: UUID?)
        case pinned(folder: UUID?)
    }

    private func listKey(_ tab: Tab) -> ListKey? {
        if tab.kind == .normal, space.tabs.contains(tab) { return .today(group: displayedGroup(tab)?.id) }
        if tab.kind == .pinned, space.pinned.contains(tab) { return .pinned(folder: space.folder(id: tab.folderID)?.id) }
        return nil
    }

    /// Split groups shown as one combined row: their panes (those not being dragged) are in one
    /// list of this space (Today, a group, Pinned or a folder), the row where the first of them is.
    private func mergedSplits() -> [ArcSplitGroup] {
        chrome.splitGroups.filter { group in
            let shown = group.tabs.filter { !isHidden($0) }
            guard shown.count >= 2, let key = listKey(shown[0]) else { return false }
            return shown.dropFirst().allSatisfy { listKey($0) == key }
        }
    }

    func row(for tab: Tab) -> ArcTabRowView? { rows[ObjectIdentifier(tab)] }

    /// The divider row frame in document coordinates (self-test).
    var testDividerFrame: NSRect? { divider.frame }
    var testDividerShown: Bool { !divider.isHidden }
    var testNewTabFrame: NSRect { newTabRow.frame }
    var testHeaderTitle: String { header.testTitle }

    func splitRow(for tab: Tab) -> ArcSplitRowView? {
        let groups = chrome.splitGroups
        return splitRows.values.first { row in row.group.tabs.contains(tab) && groups.contains { $0 === row.group } }
    }

    func folderRow(for folder: PinnedFolder) -> ArcFolderRowView? { folderRows[folder.id] }

    /// Selection, split, previous-tab and multi-select highlights.
    func updateSelection(relayout: Bool = true) {
        let id = space.selectedTabID
        let previous = selectedID
        selectedID = id
        let highlights = ArcRowHighlights(chrome)
        for row in rows.values { row.setCurrent(row.tab.id == id); row.refreshState(highlights) }
        // A collapsed group shows its selected tab: a selection that enters or leaves one moves rows.
        if relayout, previous != id, !groupRows.isEmpty,
           [previous, id].contains(where: { tabID in
               tabID.flatMap { chrome.model.tab(id: $0) }.flatMap(displayedGroup)?.isCollapsed == true
           }) {
            layoutRows(animated: window != nil)
        }
        // A collapsed group's folder is ajar while it shows the selected tab (Ardia).
        if previous != id, !groupRows.isEmpty {
            for header in groupRows.values where header.group.isCollapsed { header.updateIfNeeded(count: header.tabCount) }
        }
        guard !splitRows.isEmpty else { return }
        let selected = chrome.model.selectedTab
        for row in splitRows.values { row.refreshState(selected: selected) }
    }

    func spaceChanged() { header.update() }

    /// The command bar is open for a new tab: "+ New Tab" shows as the current row.
    func setNewTabActive(_ active: Bool) { newTabRow.isActive = active }
    var isNewTabActive: Bool { newTabRow.isActive }

    func beginRename() { header.beginRename() }

    private func toggleCollapsed() { setPinnedCollapsed(!isPinnedCollapsed) }

    func setPinnedCollapsed(_ collapsed: Bool) {
        if collapsed { Self.collapsed.insert(space.id) } else { Self.collapsed.remove(space.id) }
        header.update()
        layoutRows(animated: true)
    }

    func scrollToVisible(_ view: NSView) {
        document.scrollToVisible(view.frame.insetBy(dx: 0, dy: -Self.fadeLength))
    }

    func scrollToSelected() {
        guard let id = selectedID, let tab = chrome.model.tab(id: id) else { return }
        let view: NSView? = splitRow(for: tab) ?? row(for: tab)
        guard let view, !view.isHidden else { return }
        document.scrollToVisible(view.frame.insetBy(dx: 0, dy: -Self.fadeLength))
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        layoutRows(animated: false)
    }

    /// A drop slot: a laid-out entry and what dropping on it means.
    private struct Slot {
        /// `span`: the entries a row stands for (a split's row: its panes).
        enum Kind {
            case pinnedTab(item: Int, span: Int)
            case folder(PinnedFolder, item: Int)
            case child(PinnedFolder, child: Int, item: Int, last: Bool, span: Int)
            case today(start: Int, count: Int)
            /// A group's chip row; `start`/`count`: its tabs in the Today list.
            case groupHeader(TabGroup, start: Int, count: Int)
            case groupMember(TabGroup, child: Int, start: Int, count: Int, last: Bool, span: Int)
        }
        var frame: NSRect
        var kind: Kind
    }

    private struct Plan {
        var frames: [ObjectIdentifier: NSRect] = [:]
        var folderFrames: [UUID: NSRect] = [:]
        var splitFrames: [UUID: NSRect] = [:]
        var groupFrames: [UUID: NSRect] = [:]
        var containerFrames: [UUID: NSRect] = [:]
        /// Where the tabs of a collapsed group go: under its chip.
        var tucked: [ObjectIdentifier: NSRect] = [:]
        var header = NSRect.zero
        var divider = NSRect.zero
        var newTab = NSRect.zero
        var dividerLine: CGFloat = 0
        var showsDivider = false
        var height: CGFloat = 0
        var pinnedSlots: [Slot] = []
        var todaySlots: [Slot] = []
        var pinnedItemCount = 0
        var todayCount = 0
        var gapFrame: NSRect?
        var afterGroup: Int?
        var dropFolder: UUID?
        var dropGroup: UUID?
    }

    private func plan(width: CGFloat, withGap: Bool) -> Plan {
        var plan = Plan()
        plan.frames.reserveCapacity(space.pinned.count + space.tabs.count)
        let pad = ArcMetrics.padding
        let rowWidth = max(0, width - pad * 2)
        let pitch = ArcMetrics.rowPitch
        let rowHeight = ArcMetrics.rowHeight
        let gap = withGap ? self.gap : nil
        plan.header = NSRect(x: pad, y: headerTop, width: rowWidth, height: headerHeight)
        var y = listTop
        var last: CGFloat?
        func place(_ height: CGFloat = rowHeight, indent: CGFloat = 0, trailing: CGFloat = 0, advance: CGFloat = pitch) -> NSRect {
            let frame = NSRect(x: pad + indent, y: y, width: rowWidth - indent - trailing, height: height)
            last = y + height
            y += advance
            return frame
        }
        // A dragged group leaves a slot the size of its chip row.
        func openGap() {
            if case .group(let id, _) = gap {
                plan.dropGroup = id
                plan.gapFrame = NSRect(x: pad + ArcGroupMetrics.indent, y: y,
                                       width: rowWidth - ArcGroupMetrics.indent - ArcGroupMetrics.inset, height: rowHeight)
            } else if case .today = gap, hiddenGroup == nil {
                plan.gapFrame = NSRect(x: pad, y: y, width: rowWidth, height: rowHeight)
            }
            if hiddenGroup != nil {
                last = y + ArcGroupMetrics.headerHeight
                y += ArcGroupMetrics.headerAdvance
            } else {
                last = y + rowHeight
                y += pitch
            }
        }

        // Splits shown as one row: where their first pane is, the other panes' places skipped.
        var merged: [ObjectIdentifier: ArcSplitGroup] = [:]
        for group in mergedSplits() {
            for tab in group.tabs where merged[ObjectIdentifier(tab)] == nil && !isHidden(tab) { merged[ObjectIdentifier(tab)] = group }
        }
        var placedSplits = Set<UUID>()
        /// How many entries from `start` of `list` are panes of `group` (the split row's span).
        func span(of group: ArcSplitGroup, in list: [Tab?], from start: Int) -> Int {
            var count = 1
            while start + count < list.count, let next = list[start + count], group.contains(next) { count += 1 }
            return count
        }
        let items = space.pinnedItems(excluding: hiddenTabs)
        plan.pinnedItemCount = items.count
        if !isPinnedCollapsed {
            let children = space.childrenByFolder(excluding: hiddenTabs)
            for (index, item) in items.enumerated() {
                if case .tab(let tab) = item, let group = merged[ObjectIdentifier(tab)], placedSplits.contains(group.id) { continue }
                if gap == .pinned(index) { openGap() }
                switch item {
                case .tab(let tab):
                    let frame = place()
                    if let group = merged[ObjectIdentifier(tab)] {
                        placedSplits.insert(group.id)
                        plan.splitFrames[group.id] = frame
                        plan.pinnedSlots.append(Slot(frame: frame, kind: .pinnedTab(item: index, span: span(of: group, in: items.map(\.tab), from: index))))
                        continue
                    }
                    plan.frames[ObjectIdentifier(tab)] = frame
                    plan.pinnedSlots.append(Slot(frame: frame, kind: .pinnedTab(item: index, span: 1)))
                case .folder(let folder):
                    let frame = place()
                    plan.folderFrames[folder.id] = frame
                    plan.pinnedSlots.append(Slot(frame: frame, kind: .folder(folder, item: index)))
                    let kids = children[folder.id] ?? []
                    if folder.isCollapsed {
                        if case .folder(let id, _) = gap, id == folder.id { plan.dropFolder = id }
                        continue
                    }
                    for (c, child) in kids.enumerated() {
                        let split = merged[ObjectIdentifier(child)]
                        if let split, placedSplits.contains(split.id) { continue }
                        if gap == .folder(folder.id, c) { openGap() }
                        let childFrame = place(indent: childIndent)
                        var count = 1
                        if let split {
                            placedSplits.insert(split.id)
                            plan.splitFrames[split.id] = childFrame
                            count = span(of: split, in: kids, from: c)
                        } else {
                            plan.frames[ObjectIdentifier(child)] = childFrame
                        }
                        plan.pinnedSlots.append(Slot(frame: childFrame, kind: .child(folder, child: c, item: index,
                                                                                     last: c + count == kids.count, span: count)))
                    }
                    if gap == .folder(folder.id, kids.count) { openGap() }
                }
            }
            if gap == .pinned(items.count) { openGap() }
        } else if case .pinned = gap {
            last = y + rowHeight
        }
        // Arc draws the divider (with "Clear") whenever there are Today tabs; with
        // none, "+ New Tab" follows on the row pitch.
        // Measured: the line is 14.5 pt under the last pinned row (or the title),
        // "+ New Tab" starts 16 pt under it.
        let today = todayTabs()
        // Keep the header available while its only tab is being dragged.
        let source = hiddenTabs.first.flatMap { displayedGroup($0) }
        let hasToday = !today.isEmpty || hiddenGroup != nil || source != nil
        let showsDivider = hasToday && !chrome.model.isPrivate
        plan.showsDivider = showsDivider
        if showsDivider {
            let line = (last ?? plan.header.maxY) + 14.5
            plan.dividerLine = line
            plan.divider = NSRect(x: pad, y: line - 14, width: rowWidth, height: 28)
            plan.newTab = NSRect(x: pad, y: line + 16, width: rowWidth, height: rowHeight)
        } else {
            // Drops above the middle of the gap still pin.
            plan.newTab = NSRect(x: pad, y: y, width: rowWidth, height: rowHeight)
            plan.dividerLine = plan.newTab.minY - (pitch - rowHeight) / 2
            plan.divider = NSRect(x: pad, y: plan.dividerLine - 14, width: rowWidth, height: 28)
        }
        y = plan.newTab.minY + pitch

        plan.todayCount = today.count
        var position: [ObjectIdentifier: Int] = [:]
        position.reserveCapacity(today.count)
        for (index, tab) in today.enumerated() { position[ObjectIdentifier(tab)] = index }
        var skip: Set<ObjectIdentifier> = []
        let inset = ArcGroupMetrics.inset
        for item in todayItems(source == nil ? today : space.tabs) {
            switch item {
            case .tab(let tab):
                let index = position[ObjectIdentifier(tab)] ?? 0
                if skip.contains(ObjectIdentifier(tab)) || isHidden(tab) { continue }
                if gap == .today(index) { openGap() }
                if let group = merged[ObjectIdentifier(tab)] {
                    let frame = place()
                    plan.splitFrames[group.id] = frame
                    for other in group.tabs where other !== tab { skip.insert(ObjectIdentifier(other)) }
                    // The panes that follow this one in the list move with the row.
                    var count = 1
                    while count < today.count - index, group.contains(today[index + count]) { count += 1 }
                    plan.todaySlots.append(Slot(frame: frame, kind: .today(start: index, count: count)))
                } else {
                    let frame = place()
                    plan.frames[ObjectIdentifier(tab)] = frame
                    plan.todaySlots.append(Slot(frame: frame, kind: .today(start: index, count: 1)))
                }
            case .group(let group, let all):
                let members = source === group ? all.filter { !isHidden($0) } : all
                let start = members.first.flatMap { position[ObjectIdentifier($0)] } ?? space.tabs.firstIndex(of: all[0]) ?? 0
                let count = members.count
                // A sole member in flight leaves an empty header. Its outside
                // position is the next item's index, so open that gap only once.
                if count > 0 && gap == .today(start) { openGap() }
                // Collapsed, the card still shows the selected tab under the header (Dia); while that
                // tab is lifted for a drag inside its group, its slot stays open.
                let selected = group.isCollapsed ? all.first { $0.id == space.selectedTabID } : nil
                let shown = selected.flatMap { isHidden($0) ? nil : $0 }
                var targeted = false
                if case .group(let id, _) = gap, id == group.id { targeted = true }
                let lifted = selected != nil && shown == nil && targeted
                let alone = group.isCollapsed && shown == nil && !lifted
                // One card: the header, then the tabs (open) or the selected tab (collapsed) under it.
                let header = place(ArcGroupMetrics.headerHeight,
                                   advance: alone ? ArcGroupMetrics.headerAdvance : ArcGroupMetrics.headerHeight + ArcGroupMetrics.headerGap)
                plan.groupFrames[group.id] = header
                plan.todaySlots.append(Slot(frame: header, kind: .groupHeader(group, start: start, count: count)))
                let indent = ArcGroupMetrics.indent
                if group.isCollapsed {
                    if targeted { plan.dropGroup = group.id }
                    for tab in members where tab !== shown {
                        plan.tucked[ObjectIdentifier(tab)] = NSRect(x: pad + indent, y: header.minY,
                                                                   width: rowWidth - indent - inset, height: rowHeight)
                    }
                    if alone {
                        plan.containerFrames[group.id] = header
                        continue
                    }
                    let frame = place(indent: indent, trailing: inset)
                    if let shown, let child = members.firstIndex(where: { $0 === shown }) {
                        // A selected split pane shows its whole split row in the collapsed card.
                        var length = 1
                        if let split = merged[ObjectIdentifier(shown)], !placedSplits.contains(split.id),
                           let first = members.firstIndex(where: { split.contains($0) }) {
                            placedSplits.insert(split.id)
                            plan.splitFrames[split.id] = frame
                            length = span(of: split, in: members, from: first)
                            for tab in members where split.contains(tab) { plan.tucked[ObjectIdentifier(tab)] = nil }
                        } else {
                            plan.frames[ObjectIdentifier(shown)] = frame
                        }
                        plan.todaySlots.append(Slot(frame: frame, kind: .groupMember(group, child: child, start: start, count: count,
                                                                                     last: true, span: length)))
                    } else if let selected, let child = all.firstIndex(where: { $0 === selected }) {
                        // The lifted tab's open slot: dropping on it keeps the tab where it was.
                        plan.todaySlots.append(Slot(frame: frame, kind: .groupMember(group, child: child, start: start, count: count,
                                                                                     last: true, span: 1)))
                    }
                } else {
                    for (c, tab) in members.enumerated() {
                        let split = merged[ObjectIdentifier(tab)]
                        if let split, placedSplits.contains(split.id) { continue }
                        if gap == .group(group.id, c) { openGap() }
                        let frame = place(indent: indent, trailing: inset)
                        var length = 1
                        if let split {
                            placedSplits.insert(split.id)
                            plan.splitFrames[split.id] = frame
                            length = span(of: split, in: members, from: c)
                        } else {
                            plan.frames[ObjectIdentifier(tab)] = frame
                        }
                        plan.todaySlots.append(Slot(frame: frame, kind: .groupMember(group, child: c, start: start, count: count,
                                                                                     last: c + length == count, span: length)))
                    }
                    if gap == .group(group.id, count) {
                        plan.afterGroup = start + count
                        openGap()
                    }
                }
                // The tabs' own 5 pt gap after the last one stays; the padding comes before it.
                let bottom = max(header.maxY, last ?? header.maxY) + ArcGroupMetrics.bottomPadding
                if y < bottom + pitch - rowHeight { y = bottom + pitch - rowHeight }
                last = bottom
                plan.containerFrames[group.id] = NSRect(x: pad, y: header.minY, width: rowWidth, height: bottom - header.minY)
            }
        }
        if gap == .today(today.count) { openGap() }
        plan.height = y + (!hiddenTabs.isEmpty ? pitch : 8)
        return plan
    }

    func layoutRows(animated: Bool) {
        let width = bounds.width
        guard width > 0 else { return }
        let plan = plan(width: width, withGap: true)
        displayedPlan = plan
        CATransaction.arcWithoutAnimation {
            dropHint.isHidden = plan.gapFrame == nil || splitTarget != nil
            if let frame = plan.gapFrame {
                dropHint.frame = frame
                let color = plan.dropGroup.flatMap { self.groupRows[$0]?.group.color.cgColor(dark: self.isDarkAppearance) }
                    ?? NSColor.controlAccentColor.cgColor
                dropHint.backgroundColor = color.copy(alpha: 0.12)
                dropHint.borderColor = color.copy(alpha: 0.62)
            }
        }
        let height = max(plan.height, scrollView.contentSize.height)
        document.frame = NSRect(x: 0, y: 0, width: width, height: height)
        updateFade()
        // Groups whose collapse state changed since the last layout animate it:
        // their tabs slide under the chip (or out of it) and fade, the rows
        // below follow, with Brave's 200 ms ease-out. Reduce Motion: fades only.
        var toggled = Set<UUID>()
        var known: [UUID: Bool] = [:]
        for (id, row) in groupRows {
            known[id] = row.group.isCollapsed
            if let before = knownCollapsed[id], before != row.group.isCollapsed { toggled.insert(id) }
        }
        knownCollapsed = known
        let collapsing = animated && !toggled.isEmpty
        let slides = !Motion.reduceMotion
        var tucked: [NSView] = []
        // Only rows that can be seen move or fade: with hundreds of tabs an animation each for
        // the ones scrolled away cost more than the rest of the change. One page above and below
        // the visible part counts as seen, for a list that scrolls meanwhile.
        let seen = scrollView.documentVisibleRect.insetBy(dx: 0, dy: -scrollView.contentSize.height)
        func position(_ view: NSView, _ frame: NSRect?, group: UUID? = nil, key: ObjectIdentifier? = nil) {
            let from = view.frame, to = frame ?? from
            let isSeen = min(from.minY, to.minY) < seen.maxY && max(from.maxY, to.maxY) > seen.minY
            if isSeen, frame != nil { (view as? ArcTabRowView)?.setNear(true) }
            let animated = animated && isSeen
            let changing = animated && group.map(toggled.contains) == true
            guard let frame else {
                if changing, let key, let tuck = plan.tucked[key], !view.isHidden {
                    // Collapse: under the chip, fading; hidden when the animation ends.
                    if slides { view.animator().frame = tuck }
                    view.animator().alphaValue = 0
                    tucking.insert(ObjectIdentifier(view))
                    tucked.append(view)
                } else if !tucking.contains(ObjectIdentifier(view)) || !animated {
                    tucking.remove(ObjectIdentifier(view))
                    view.isHidden = true
                    view.alphaValue = 1
                }
                return
            }
            let wasTucking = tucking.remove(ObjectIdentifier(view)) != nil
            if changing, view.isHidden || wasTucking, key != nil,
               let tuck = self.tuckOrigin(of: view, to: frame, header: group.flatMap { plan.groupFrames[$0] }) {
                // Expand: out from under the chip.
                if view.isHidden {
                    view.frame = slides ? tuck : frame
                    view.alphaValue = 0
                    view.isHidden = false
                }
                if slides { view.animator().frame = frame } else { view.frame = frame }
                view.animator().alphaValue = 1
            } else if view.isHidden || view.frame.isEmpty {
                // New or re-appearing (opened folder, end of a drag): in place, fading in.
                view.frame = frame
                view.isHidden = false
                if animated {
                    view.alphaValue = 0
                    view.animator().alphaValue = 1
                } else {
                    view.alphaValue = 1
                }
            } else {
                if view.frame != frame { (animated && slides ? view.animator() : view).frame = frame }
                if wasTucking || view.alphaValue < 1 { (animated ? view.animator() : view).alphaValue = 1 }
            }
        }
        let apply = {
            self.header.frame = plan.header
            (animated && !self.divider.isHidden && slides ? self.divider.animator() : self.divider).frame = plan.divider
            self.divider.isHidden = !plan.showsDivider
            (animated && slides ? self.newTabRow.animator() : self.newTabRow).frame = plan.newTab
            for (key, row) in self.rows {
                position(row, plan.frames[key], group: row.tab.kind == .normal ? row.tab.groupID : nil, key: key)
            }
            for (id, row) in self.folderRows {
                position(row, plan.folderFrames[id])
                row.isDropTarget = plan.dropFolder == id
            }
            for (id, row) in self.splitRows { position(row, plan.splitFrames[id]) }
            for (id, row) in self.groupRows {
                position(row, plan.groupFrames[id])
                row.isDropTarget = plan.dropGroup == id
                row.isAlone = (plan.containerFrames[id]?.height ?? 0) <= ArcGroupMetrics.headerHeight
            }
            for (id, container) in self.containers { position(container, plan.containerFrames[id], group: id) }
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                if collapsing {
                    context.duration = Motion.scaled(ArcGroupMetrics.collapseDuration)
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                } else {
                    // Quick, soft landing (no overshoot: rows must not cross each other).
                    context.duration = self.gap != nil || !self.hiddenTabs.isEmpty ? 0.115 : 0.18
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                }
                context.allowsImplicitAnimation = false
                apply()
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for view in tucked where self.tucking.remove(ObjectIdentifier(view)) != nil {
                        view.isHidden = true
                        view.alphaValue = 1
                    }
                    self.updateNearRows(letGo: true)
                }
            })
        } else {
            apply()
        }
        updateNearRows(letGo: !animated)
        updateRowAppearances()
    }

    /// Where a group's tab starts when the group expands: under the header.
    private func tuckOrigin(of view: NSView, to frame: NSRect, header: NSRect?) -> NSRect? {
        guard let header else { return nil }
        return NSRect(x: frame.minX, y: header.minY, width: frame.width, height: frame.height)
    }

    // MARK: Drag and drop

    /// The tab a drop of `dragged` at `point` would open beside: the middle half of another tab's
    /// row (or of a split's with room for one more). A row's edges reorder.
    private func splitTarget(at point: NSPoint, dragging dragged: Tab) -> Tab? {
        let plan = displayedPlan ?? self.plan(width: bounds.width, withGap: true)
        func isMiddle(_ f: NSRect) -> Bool {
            point.x >= f.minX && point.x < f.maxX && abs(point.y - f.midY) <= f.height * 0.25
        }
        if let key = plan.frames.first(where: { isMiddle($0.value) })?.key {
            return rows[key].map(\.tab).flatMap { chrome.canSplit(dragged, onto: $0) ? $0 : nil }
        }
        guard let id = plan.splitFrames.first(where: { isMiddle($0.value) })?.key else { return nil }
        return splitRows[id]?.group.tabs.last.flatMap { chrome.canSplit(dragged, onto: $0) ? $0 : nil }
    }

    /// Use the model frames we actually displayed. A drag inside the open slot
    /// holds its target, independent of in-flight row animations.
    /// `dragged`: the single tab being dragged, which may also open beside another (nil: a page's
    /// link or a whole split, which only find a place in the list).
    func dropTarget(at point: NSPoint, dragging dragged: Tab? = nil) -> ArcDropTarget {
        let local = document.convert(point, from: self)
        if let dragged, let tab = splitTarget(at: local, dragging: dragged) { return .tab(tab.id) }
        let y = local.y
        let plan: Plan
        switch gap {
        case .pinned, .folder:
            // Pinned folders use their original gap-free hit testing. Over a tab's row, what is on
            // screen counts: the edge next to the open slot keeps it, so the row's middle can be reached.
            let shown = displayedPlan.flatMap { plan in
                plan.pinnedSlots.contains { slot in
                    switch slot.kind {
                    case .pinnedTab, .child: slot.frame.contains(local)
                    default: false
                    }
                } ? plan : nil
            }
            plan = shown ?? self.plan(width: bounds.width, withGap: false)
        default:
            plan = displayedPlan ?? self.plan(width: bounds.width, withGap: true)
        }
        let half = (ArcMetrics.rowPitch - ArcMetrics.rowHeight) / 2
        if y < plan.dividerLine {
            if isPinnedCollapsed { return .pinned(plan.pinnedItemCount) }
            guard let slot = plan.pinnedSlots.first(where: { y < $0.frame.maxY + half }) else {
                return .pinned(plan.pinnedItemCount)
            }
            let f = slot.frame
            let rel = (y - f.minY) / max(1, f.height)
            switch slot.kind {
            case .pinnedTab(let item, let span):
                return y < f.midY ? .pinned(item) : .pinned(item + span)
            case .folder(let folder, let item):
                if rel < 0.25 { return .pinned(item) }
                if folder.isCollapsed {
                    return rel > 0.8 ? .pinned(item + 1) : .folder(folder.id, space.children(of: folder, excluding: hiddenTabs).count)
                }
                return .folder(folder.id, 0)
            case .child(let folder, let child, let item, let last, let span):
                if y < f.midY { return .folder(folder.id, child) }
                if last, rel > 0.9 { return .pinned(item + 1) }
                return .folder(folder.id, child + span)
            case .today, .groupHeader, .groupMember:
                return .pinned(plan.pinnedItemCount)
            }
        }
        let tail: CGFloat = 9
        if let frame = plan.gapFrame, let gap, y >= frame.minY - half,
           y < frame.maxY + (plan.afterGroup == nil ? half : tail) {
            if let after = plan.afterGroup, local.x < ArcMetrics.padding + ArcGroupMetrics.gutter {
                return .today(after)
            }
            return gap
        }
        // Capture the lower half of the last row and the space just beneath it.
        // Pulling into the left gutter (left of where the tabs' favicons start) makes an ungrouped drop explicit.
        guard let slot = plan.todaySlots.first(where: {
            if case .groupMember(_, _, _, _, true, _) = $0.kind { return y < $0.frame.maxY + tail }
            return y < $0.frame.maxY + half
        }) else { return .today(plan.todayCount) }
        let f = slot.frame
        let rel = (y - f.minY) / max(1, f.height)
        switch slot.kind {
        case .today(let start, let count):
            return y < f.midY ? .today(start) : .today(start + count)
        case .groupHeader(let group, let start, let count):
            // Top of the chip row: before the group; a collapsed group takes the
            // tab at its end (its bottom edge: after it); an open one at its top.
            if rel < 0.3 { return .today(start) }
            // A collapsed card that shows its selected tab continues under the header.
            let alone = plan.containerFrames[group.id].map { $0.height <= f.height } ?? true
            if group.isCollapsed { return rel > 0.8 && alone ? .today(start + count) : .group(group.id, count) }
            return .group(group.id, 0)
        case .groupMember(let group, let child, let start, let count, let last, let span):
            if y < f.midY { return .group(group.id, child) }
            if last, local.x < ArcMetrics.padding + ArcGroupMetrics.gutter { return .today(start + count) }
            return .group(group.id, child + span)
        default:
            return .today(plan.todayCount)
        }
    }

    /// Where a dragged group chip lands: an index into the Today tabs counted
    /// without the group's own tabs, never inside another group (nil: not in
    /// the Today list).
    func groupDropTarget(at point: NSPoint) -> ArcDropTarget? {
        let y = document.convert(point, from: self).y
        let plan = plan(width: bounds.width, withGap: false)
        guard y >= plan.dividerLine else { return nil }
        let half = (ArcMetrics.rowPitch - ArcMetrics.rowHeight) / 2
        guard let slot = plan.todaySlots.first(where: { y < $0.frame.maxY + half }) else { return .today(plan.todayCount) }
        let f = slot.frame
        switch slot.kind {
        case .today(let start, let count):
            return y < f.midY ? .today(start) : .today(start + count)
        case .groupHeader(let group, let start, let count):
            // Before the other group, or after it when it is collapsed (open: over its tabs).
            if y < f.midY { return .today(start) }
            return group.isCollapsed ? .today(start + count) : .today(start)
        case .groupMember(let group, let child, let start, let count, _, _):
            // Over another group's tabs: before it in its top half, else after it (a collapsed
            // card's selected tab is its bottom).
            if group.isCollapsed { return .today(start + count) }
            return child < count / 2 ? .today(start) : .today(start + count)
        default:
            return .today(plan.todayCount)
        }
    }

    /// Keep the source slot open on mouse-down so the list never jumps up
    /// a row and immediately opens the same space again.
    func sourceSlot(for tab: Tab) -> ArcDropTarget? {
        guard tab.kind == .normal, let index = space.tabs.firstIndex(of: tab), splitRow(for: tab) == nil else { return nil }
        if let group = displayedGroup(tab) {
            return .group(group.id, space.tabs[..<index].filter { $0.groupID == group.id }.count)
        }
        return .today(index)
    }

    /// The slot a split's row leaves while it is dragged by it: where its first pane is, counted
    /// without its panes (nil: the split is not in this space's list).
    func sourceSlot(forSplit group: ArcSplitGroup) -> ArcDropTarget? {
        let panes = group.tabs
        func isPane(_ tab: Tab) -> Bool { panes.contains { $0 === tab } }
        guard let first = panes.first, let key = listKey(first) else { return nil }
        switch key {
        case .today(let groupID?):
            let members = space.tabs.filter { $0.kind == .normal && $0.groupID == groupID }
            guard let index = members.firstIndex(where: isPane) else { return nil }
            return .group(groupID, members[..<index].filter { !isPane($0) }.count)
        case .today(nil):
            guard let index = space.tabs.firstIndex(where: isPane) else { return nil }
            return .today(space.tabs[..<index].filter { !isPane($0) }.count)
        case .pinned(let folderID?):
            guard let folder = space.folder(id: folderID) else { return nil }
            let kids = space.children(of: folder)
            guard let index = kids.firstIndex(where: isPane) else { return nil }
            return .folder(folderID, kids[..<index].filter { !isPane($0) }.count)
        case .pinned(nil):
            let items = space.pinnedItems()
            guard let index = items.firstIndex(where: { $0.tab.map(isPane) == true }) else { return nil }
            return .pinned(items[..<index].filter { $0.tab.map(isPane) != true }.count)
        }
    }

    func setDragState(hidden: Tab?, gap: ArcDropTarget?, animated: Bool) {
        setDragState(hidden: hidden.map { [$0] } ?? [], gap: gap, animated: animated)
    }

    /// `hidden`: the tabs being dragged (a split's panes when its row is), out of the list meanwhile.
    func setDragState(hidden: [Tab], gap: ArcDropTarget?, animated: Bool) {
        let hiddenChanged = !hidden.elementsEqual(hiddenTabs, by: { $0 === $1 })
        if case .tab(let id) = gap, !hiddenChanged {
            markSplitTarget(chrome.model.tab(id: id))
            return
        }
        markSplitTarget(nil)
        guard hiddenChanged || gap != self.gap else { return }
        hiddenTabs = hidden
        self.gap = gap
        if hiddenChanged { reload(layout: false) }
        layoutRows(animated: animated)
    }

    /// The row under a tab dragged onto it shows both halves of the split it would become.
    private func markSplitTarget(_ tab: Tab?) {
        let row: NSView? = tab.flatMap { splitRow(for: $0) ?? rows[ObjectIdentifier($0)] }
        guard row !== splitTarget else { return }
        splitTarget = row
        dropHint.isHidden = displayedPlan?.gapFrame == nil || row != nil
        guard let row else { splitHint.removeFromSuperview(); return }
        splitHint.panes = tab.flatMap { chrome.splitGroup(for: $0)?.count } ?? 1
        splitHint.frame = row.frame
        document.addSubview(splitHint, positioned: .above, relativeTo: nil)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// The tab whose row shows the split hint (tests).
    var testSplitTarget: NSView? { splitTarget }

    /// A group's chip is being dragged (nil: the drag ended).
    func setDraggedGroup(_ id: UUID?, animated: Bool) {
        guard id != hiddenGroup else { return }
        hiddenGroup = id
        if id == nil { gap = nil }
        layoutRows(animated: animated)
    }

    private var lastScrollTime: TimeInterval = 0

    func autoscroll(for point: NSPoint) {
        let local = scrollView.contentView.convert(point, from: self)
        let visible = scrollView.contentView.bounds
        var origin = visible.origin
        let edge: CGFloat = 32
        let strength = max(0, local.y - visible.maxY + edge) - max(0, visible.minY + edge - local.y)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(0.06, now - lastScrollTime)
        lastScrollTime = now
        guard strength != 0, local.y >= visible.minY, local.y <= visible.maxY else { return }
        origin.y += max(-1, min(1, strength / edge)) * 440 * elapsed
        origin.y = max(0, min(origin.y, document.frame.height - visible.height))
        guard origin.y != visible.minY else { return }
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

// MARK: - Header

/// The space title row: icon (in the space's color) + name in the muted sidebar ink. Hovering shows a
/// collapse chevron (in place of the icon) and a "⋯" menu button.
final class ArcSpaceHeader: ArcHoverView, NSTextFieldDelegate {
    let space: Space
    unowned let chrome: ArcChrome
    private let icon = ArcIconLayer()
    private let chevron = ArcIconButton(symbol: "chevron.down", size: 10, weight: .bold)
    private let name = NSTextField(labelWithString: "")
    private let more = ArcIconButton(symbol: "ellipsis", size: 13, weight: .bold)
    private var editor: NSTextField?
    var onToggleCollapse: (() -> Void)?

    init(space: Space, chrome: ArcChrome) {
        self.space = space
        self.chrome = chrome
        super.init(frame: .zero)
        layer?.addSublayer(icon)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = ArcColor.sidebarForeground
        name.lineBreakMode = .byTruncatingTail
        addSubview(name)
        chevron.isHidden = true
        chevron.tintColor = ArcColor.sidebarForegroundDarker
        chevron.onClick = { [unowned self] in self.onToggleCollapse?() }
        addSubview(chevron)
        more.isHidden = true
        more.tintColor = ArcColor.sidebarForegroundDarker
        more.onClick = { [unowned self] in
            let menu = self.chrome.spaceMenu(for: self.space)
            menu.popUp(positioning: nil, at: NSPoint(x: self.more.frame.minX, y: self.more.frame.maxY + 4), in: self)
        }
        addSubview(more)
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    func update() {
        // Private windows: Arc's "Incognito Tabs" title, no icon.
        let isPrivate = chrome.model.isPrivate
        name.stringValue = isPrivate ? "Private Tabs" : space.name
        let collapsed = ArcSpaceView.collapsedState(space)
        chevron.setSymbol(collapsed ? "chevron.right" : "chevron.down", size: 10, weight: .bold)
        let iconName = space.icon.isEmpty || isPrivate ? "circle.fill" : space.icon
        let isDot = iconName == "circle.fill"
        icon.isHidden = isDot
        if !isDot { icon.setSymbol(iconName, size: 13, weight: .semibold, scale: window?.backingScaleFactor ?? 2) }
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        update()
    }

    override func hoverChanged() {
        let collapsed = ArcSpaceView.collapsedState(space)
        chevron.isHidden = !(isHovered || collapsed) || editor != nil
        more.isHidden = !isHovered || editor != nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let showsIcon = !icon.isHidden && chevron.isHidden
        CATransaction.arcWithoutAnimation {
            icon.frame = CGRect(x: 10, y: (h - 16) / 2, width: 16, height: 16)
            icon.opacity = showsIcon ? 1 : 0
        }
        chevron.frame = NSRect(x: 6, y: (h - 22) / 2, width: 22, height: 22)
        let x: CGFloat = (!icon.isHidden || !chevron.isHidden) ? 34 : 7
        more.frame = NSRect(x: bounds.width - 30, y: (h - 24) / 2, width: 24, height: 24)
        let nameHeight: CGFloat = 17
        let trailing: CGFloat = more.isHidden ? 6 : 34
        let dy: CGFloat = chrome.model.isPrivate ? 2 : 0
        name.frame = NSRect(x: x, y: (h - nameHeight) / 2 + dy, width: max(0, bounds.width - x - trailing), height: nameHeight)
        editor?.frame = name.frame.insetBy(dx: -3, dy: -2)
    }

    var testTitle: String { name.stringValue }

    override func updateLayer() {
        // The space's icon in its color (the name keeps the sidebar's ink).
        let color = chrome.model.isPrivate ? SpaceColor.gray : space.color
        icon.tint = (color.isNeutral ? ArcColor.sidebarForeground : color.ink).cgColor
        name.textColor = ArcColor.sidebarForeground
        layer?.backgroundColor = nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, name.frame.insetBy(dx: -2, dy: -4).contains(point),
           point.x < name.frame.minX + name.attributedStringValue.size().width + 4 {
            beginRename()
        } else {
            arcDragWindow(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { chrome.spaceMenu(for: space) }

    // MARK: Rename in place

    func beginRename() {
        guard editor == nil else { return }
        let field = NSTextField(string: space.name)
        field.font = name.font
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = ArcColor.tabCurrent
        field.textColor = ArcColor.titleSelected
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        editor = field
        name.isHidden = true
        addSubview(field)
        hoverChanged()
        layout()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) { endRename(commit: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { endRename(commit: false); return true }
        return false
    }

    private func endRename(commit: Bool) {
        guard let field = editor else { return }
        editor = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.delegate = nil
        field.removeFromSuperview()
        name.isHidden = false
        if commit, !text.isEmpty, text != space.name {
            space.name = text
            chrome.model.updateSpace(space)
        }
        update()
        hoverChanged()
        chrome.restoreWebFocus()
    }
}

extension ArcSpaceView {
    static func collapsedState(_ space: Space) -> Bool { collapsed.contains(space.id) }
}

// MARK: - Divider

/// The hairline between Pinned and Today, with "Clear" at its right end
/// (revealed on hover, like Arc).
final class ArcDividerRow: ArcHoverView {
    unowned let chrome: ArcChrome
    private let line = CALayer()
    private let clear = ArcClearButton()
    var canClear = false { didSet { hoverChanged() } }

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        line.actions = ["bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(line)
        clear.isHidden = true
        clear.onClick = { [unowned self] in self.chrome.clearToday() }
        addSubview(clear)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hoverChanged() {
        clear.isHidden = !(isHovered && canClear)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let clearWidth: CGFloat = 52
        clear.frame = NSRect(x: bounds.width - clearWidth, y: (bounds.height - 22) / 2, width: clearWidth, height: 22)
        // A hairline (one device pixel), 10 pt in from the row edges.
        let end = clear.isHidden ? bounds.width - 10 : clear.frame.minX - 6
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        CATransaction.arcWithoutAnimation {
            line.frame = CGRect(x: 10, y: 14.5 - hairline, width: max(0, end - 10), height: hairline)
        }
    }

    override func updateLayer() {
        line.backgroundColor = ArcColor.separator.cgColor
    }

    override func mouseDown(with event: NSEvent) { arcDragWindow(with: event) }
}

/// "↓ Clear" (muted, semibold).
final class ArcClearButton: ArcHoverView {
    private let label = NSTextField(labelWithString: "Clear")
    private let arrow = ArcIconLayer()
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        addSubview(label)
        layer?.addSublayer(arrow)
        arrow.setSymbol("arrow.down", size: 9, weight: .bold, scale: 2)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        arrow.setSymbol("arrow.down", size: 9, weight: .bold, scale: window?.backingScaleFactor ?? 2)
    }

    override func layout() {
        super.layout()
        let size = label.fittingSize
        label.frame = NSRect(x: bounds.width - size.width - 4, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height)
        CATransaction.arcWithoutAnimation {
            arrow.frame = CGRect(x: label.frame.minX - 13, y: (bounds.height - 12) / 2, width: 11, height: 12)
        }
    }

    override func updateLayer() {
        let color = isHovered ? ArcColor.sidebarForegroundDarker : ArcColor.sidebarForeground
        label.textColor = color
        arrow.tint = color.cgColor
        layer?.cornerRadius = 5
        layer?.backgroundColor = isPressed ? ArcColor.itemPressed.cgColor : nil
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

// MARK: - New Tab row

/// "+ New Tab": opens the command bar.
final class ArcNewTabRow: ArcHoverView {
    unowned let chrome: ArcChrome
    private let plus = ArcIconLayer()
    private let label = NSTextField(labelWithString: "New Tab")
    var isActive = false { didSet { if isActive != oldValue { needsDisplay = true } } }

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        layer?.addSublayer(plus)
        plus.setSymbol("plus", size: 14, weight: .regular, scale: 2)
        label.font = .systemFont(ofSize: 14, weight: .regular)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        plus.setSymbol("plus", size: 14, weight: .regular, scale: window?.backingScaleFactor ?? 2)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        CATransaction.arcWithoutAnimation { plus.frame = CGRect(x: 10, y: (h - 16) / 2, width: 16, height: 16) }
        label.frame = NSRect(x: 34, y: (h - 18) / 2, width: bounds.width - 42, height: 18)
    }

    override func updateLayer() {
        layer?.cornerRadius = ArcMetrics.itemRadius
        layer?.cornerCurve = .continuous
        let current = chrome.model.isPrivate ? ArcColor.privateTabCurrent : ArcColor.tabCurrent
        layer?.backgroundColor = (isActive ? current : isPressed ? ArcColor.itemPressed : isHovered ? ArcColor.itemHovered : nil)?.cgColor
        layer?.shadowColor = ArcColor.tabShadow.cgColor
        layer?.shadowOpacity = isActive ? 1 : 0
        layer?.shadowRadius = 1.5
        layer?.shadowOffset = CGSize(width: 0, height: 1)
        plus.tint = (isActive ? ArcColor.titleSelected : ArcColor.muted).cgColor
        label.textColor = isActive ? (chrome.model.isPrivate ? ArcColor.privateTitle : ArcColor.titleSelected) : ArcColor.newTabText
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { chrome.showCommandBar(.newTab) }
    }
}
