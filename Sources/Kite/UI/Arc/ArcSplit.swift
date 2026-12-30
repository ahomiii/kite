import AppKit
import WebKit

/// Arc's split view is the shared one (UI/Shared/SplitView.swift) in Arc's
/// style; this file adds Arc's own ways in and its combined sidebar row.
typealias ArcSplitGroup = SplitGroup

// MARK: - Chrome side (forwards to the window's shared SplitManager)

extension ArcChrome {
    var splitGroups: [SplitGroup] { controller.splitsIfLoaded?.groups ?? [] }
    var splitView: SplitPageView { controller.splits.view }
    func splitGroup(for tab: Tab) -> SplitGroup? { controller.splitsIfLoaded?.group(for: tab) }
    /// The group whose panes are on screen (the selected tab's).
    var visibleSplit: SplitGroup? { controller.splitsIfLoaded?.visible }

    func makeSplit(_ first: Tab, _ second: Tab, focus: Tab? = nil) { controller.splits.makeSplit(first, second, focus: focus) }
    func makeSplit(_ tabs: [Tab]) { controller.splits.split(Array(tabs.prefix(SplitManager.maxPanes))) }
    func endSplit(_ group: SplitGroup) { controller.splits.endSplit(group) }

    /// Re-draws the sidebar rows and the card after a split change (`sharedFeaturesDidChange(.split)`).
    func splitsChanged() {
        sidebar.currentSpace?.reload()
        updateCardState()
        sidebar.currentSpace?.updateSelection()
        // Another pane may be along the sidebar now (a split made, ended or rearranged).
        refreshColors()
    }

    /// Closes a tab; a split neighbor keeps the focus.
    func closeTabKeepingSplit(_ tab: Tab) {
        if controller.splitsIfLoaded?.closeKeepingPartner(tab) != true { model.close(tab) }
    }

    // ⌃⇧= / ⌃⇧−
    func addSplitRequested() { controller.addSplitView(nil) }
    func closeSplitRequested() { controller.closeSplitView(nil) }
    func openInSplit(_ url: URL) { controller.splits.openBeside(url) }

    /// A tab dropped on the content area: it joins the page (or the split on screen) there.
    @discardableResult
    func dropOnContent(_ tab: Tab, _ target: SplitDropTarget) -> Bool { controller.splits.drop(tab, on: target) }

    /// Split commands of a tab's context menu.
    func splitMenuItems(for tab: Tab) -> [NSMenuItem] {
        let splits = controller.splits
        if let group = splits.group(for: tab) {
            var items: [NSMenuItem] = [ArcMenuItem("Separate Split View") { [weak self] in
                guard let self, let group = self.splitGroup(for: tab) else { return }
                self.endSplit(group)
            }]
            let layout = NSMenuItem(title: "Split Layout", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            splits.arrangeItems(for: tab, in: group).filter { !$0.isSeparatorItem && $0.title != "Remove from Split View" }
                .forEach(submenu.addItem)
            layout.submenu = submenu
            items.append(layout)
            if group.count > 2 {
                items.append(ArcMenuItem("Remove from Split View") { [weak self] in
                    self?.controller.splitsIfLoaded?.detach(tab)
                })
            }
            return items
        }
        guard let current = model.selectedTab, tab.agentClient == nil else { return [] }
        // The page on screen: asks for the one to show beside it.
        if current === tab {
            return [ArcMenuItem("Open in Split View") { [weak self] in
                guard let self, self.model.selectedTab === tab else { return }
                self.controller.showCommandBar(.split)
            }]
        }
        if let visible = splits.visible, visible.count < SplitManager.maxPanes {
            return [ArcMenuItem("Add to Split View") { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                self.controller.splits.showBeside(tab)
            }]
        }
        return [ArcMenuItem("Open in Split View with Current Tab") { [weak self] in
            guard let self, self.model.contains(tab), self.model.selectedTab === current else { return }
            self.makeSplit(current, tab, focus: tab)
        }]
    }
}

// MARK: - Drop on the content area

/// Covers the card while a sidebar tab is dragged: dropping it there splits it with the
/// current page on the edge it is nearest to, or adds it beside a pane of the split on screen
/// (a pane of that split itself moves, or trades places when dropped on a pane's middle).
/// The page shows where it will land. When the dragged tab is the current one (pressing its row selected it),
/// `beneath` is shown while the pointer is over the page: the tab it will be next to.
final class ArcSplitDropZone: ArcFlippedView {
    unowned let chrome: ArcChrome
    private let preview = CALayer()
    private(set) var target: SplitDropTarget?
    private let dragged: Tab?, beneath: Tab?
    private var showsBeneath = false

    init(chrome: ArcChrome, dragged: Tab? = nil, beneath: Tab? = nil) {
        self.chrome = chrome
        self.dragged = dragged
        self.beneath = beneath
        super.init(frame: .zero)
        wantsLayer = true
        preview.cornerRadius = ArcMetrics.cardRadius
        preview.cornerCurve = .continuous
        preview.borderWidth = 2
        preview.opacity = 0
        layer?.addSublayer(preview)
        registerForDraggedTypes([.arcTab])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The page area the drop previews cover when no split is on screen.
    private var area: NSRect { bounds.insetBy(dx: 6, dy: 6) }

    /// Where a point (in this view) would drop `tab`; nil when it does not apply.
    func target(at point: NSPoint, dragging tab: Tab?) -> SplitDropTarget? {
        guard let tab, bounds.contains(point) else { return nil }
        return chrome.controller.splits.dropTarget(for: tab, at: point, in: self, area: area)
    }

    private func show(_ new: SplitDropTarget?) {
        guard new != target else { return }
        target = new
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.reduceMotion ? 0 : 0.15)
        if let new, let frame = chrome.controller.splits.previewFrame(for: new, in: self, area: area) {
            preview.frame = frame
            preview.opacity = 1
        } else {
            preview.opacity = 0
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            preview.backgroundColor = ArcColor.dragHint.cgColor
            preview.borderColor = chrome.palette.accent.cgColor
        }
    }

    private func draggedTab(_ info: NSDraggingInfo) -> Tab? {
        guard let text = info.draggingPasteboard.string(forType: .arcTab), let id = UUID(uuidString: text) else { return nil }
        return chrome.model.tab(id: id)
    }

    /// The pointer came over the page, or left it for the sidebar (the dragged tab is in front again).
    func setPointerInside(_ inside: Bool) {
        guard let beneath, let dragged, inside != showsBeneath else { return }
        showsBeneath = inside
        let tab = inside ? beneath : dragged
        if chrome.model.contains(tab) { chrome.model.select(tab) }
    }

    /// The drag is over; not dropped here, the dragged tab stays the current one.
    func dragEnded() { setPointerInside(false) }

    /// Drops `tab` at `point` (in this view).
    @discardableResult
    func drop(_ tab: Tab, at point: NSPoint) -> Bool {
        guard let target = target(at: point, dragging: tab) else { return false }
        show(nil)
        guard chrome.dropOnContent(tab, target) else { return false }
        showsBeneath = false   // the split has the dragged tab in front
        return true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        setPointerInside(true)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let target = target(at: convert(sender.draggingLocation, from: nil), dragging: draggedTab(sender))
        show(target)
        return target == nil ? [] : .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        show(nil)
        setPointerInside(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let tab = draggedTab(sender) else { return false }
        return drop(tab, at: convert(sender.draggingLocation, from: nil))
    }
}

// MARK: - Sidebar row

extension ArcColor {
    /// The split row's recessed well and the pills in it (Ardia's split tab: a darker well
    /// holding one pill per pane, the focused pane's raised like the current tab).
    /// Dark: the ground is near black, so the well can only be a shade lighter, the pills lighter still.
    static let splitWell = NSColor.arcDynamic(NSColor(white: 0, alpha: 0.06), NSColor(white: 1, alpha: 0.035),
                                              onGlass: (NSColor(white: 0, alpha: 0.08), NSColor(white: 0, alpha: 0.20)))
    static let splitPill = NSColor.arcDynamic(NSColor(white: 1, alpha: 0.38), NSColor(white: 1, alpha: 0.06),
                                              onGlass: (NSColor(white: 1, alpha: 0.30), NSColor(white: 1, alpha: 0.06)))
    static let splitPillHovered = NSColor.arcDynamic(NSColor(white: 1, alpha: 0.62), NSColor(white: 1, alpha: 0.11),
                                                     onGlass: (NSColor(white: 1, alpha: 0.50), NSColor(white: 1, alpha: 0.12)))
}

/// Arc's combined sidebar row for a split, after Ardia's split tab: a recessed well with one
/// pill per pane in reading order, a small gap between them; the focused pane's pill is raised
/// like the current tab. A pill too narrow for its title shows the favicon alone. Hovering a pill
/// shows its ✕ (closes that tab) and warms every sleeping pane (Preconnect.hoverTab); ⌥-click
/// separates the split.
///
/// Dragging (ArcSplitDrag.swift): the row dragged up or down, or with ⌥, carries the whole split;
/// a pill dragged sideways slides along the row and trades places with the others (the panes
/// follow in the page); pulled out of the row, it is that tab alone, and leaves the split where
/// it is dropped in the list.
final class ArcSplitRowView: ArcHoverView, NSDraggingSource {
    static let inset: CGFloat = 3
    static let gap: CGFloat = 4

    let group: ArcSplitGroup
    unowned let chrome: ArcChrome
    private var pills: [Pill] = []
    private let closeButton = ArcIconButton(symbol: "xmark", size: 10, weight: .bold)
    private var isCurrent = false
    private var selectedIndex: Int?
    private var hoveredIndex: Int? {
        didSet {
            guard hoveredIndex != oldValue else { return }
            hoverChanged()
            needsDisplay = true
            hoveredTabChanged()
        }
    }
    private var pressedIndex: Int? { didSet { if pressedIndex != oldValue { needsDisplay = true } } }
    var titleInk: NSColor? { didSet { if titleInk != oldValue { refreshState() } } }
    /// Panes being dragged on their own (out of the list meanwhile): no pill.
    var hiddenTabs: [Tab] = []
    private var mouseDownEvent: NSEvent?
    /// ⌥ was held at the press: a click separates the split, a drag carries all of it.
    private var optionPress = false
    /// A pill dragged along the row.
    private var pillDrag: PillDrag?
    /// This row started a drag session that has not ended: it stays in the view tree until then.
    private(set) var isDragSource = false
    /// The tab whose hover this row reported (Preconnect).
    private weak var reportedHover: Tab?

    /// One pane's pill: a fill layer, the favicon and the title.
    private final class Pill {
        let fill = CALayer()
        let icon = ArcIconLayer()
        let title = ArcTitleLabel()
        weak var tab: Tab?

        init() {
            fill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "shadowOpacity": NSNull()]
            fill.cornerCurve = .continuous
            title.font = .systemFont(ofSize: 14, weight: .regular)
        }

        /// Drawn over the other pills (while dragged).
        func raise(_ raised: Bool) {
            CATransaction.arcWithoutAnimation {
                fill.zPosition = raised ? 2 : 0
                icon.zPosition = raised ? 3 : 0
                title.layer?.zPosition = raised ? 3 : 0
            }
        }
    }

    /// A pill dragged along the row: `index` in `pills`, the pointer's x when it was grabbed
    /// minus the pill's x, its x now and the slot it would take.
    private struct PillDrag {
        let index: Int
        let grab: CGFloat
        var x: CGFloat
        var slot: Int
    }

    init(group: ArcSplitGroup, chrome: ArcChrome) {
        self.group = group
        self.chrome = chrome
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil))
        closeButton.isHidden = true
        closeButton.cornerRadius = 5
        closeButton.tintColor = ArcColor.muted
        closeButton.hoverColor = ArcColor.splitPillHovered
        closeButton.toolTip = "Close Tab"
        closeButton.onClick = { [unowned self] in
            guard let index = self.hoveredIndex, self.pills.indices.contains(index), let tab = self.pills[index].tab else { return }
            self.chrome.close(tab)
        }
        addSubview(closeButton)
        syncPills()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The panes with a pill, in reading order.
    var shownTabs: [Tab] { group.tabs.filter { tab in !hiddenTabs.contains { $0 === tab } } }

    /// One pill per shown pane, in the group's order. A pill stays with its tab, so panes trading
    /// places slide their pills instead of relabelling them.
    private func syncPills() {
        let tabs = shownTabs
        var spare = pills
        var result: [Pill] = []
        for tab in tabs {
            if let index = spare.firstIndex(where: { $0.tab === tab }) {
                result.append(spare.remove(at: index))
                continue
            }
            let pill = spare.isEmpty ? Pill() : spare.removeFirst()
            if pill.fill.superlayer == nil {
                layer?.addSublayer(pill.fill)
                layer?.addSublayer(pill.icon)
                addSubview(pill.title, positioned: .below, relativeTo: closeButton)
            }
            pill.tab = tab
            result.append(pill)
        }
        for pill in spare {
            pill.fill.removeFromSuperlayer()
            pill.icon.removeFromSuperlayer()
            pill.title.removeFromSuperview()
        }
        if pills.count != result.count { pillDrag = nil }
        pills = result
        needsLayout = true
    }

    func update(_ field: Tab.Field?) {
        if field == nil { syncPills() }
        for pill in pills {
            guard let tab = pill.tab else { continue }
            if field == nil || field == .title || field == .url { pill.title.stringValue = tab.displayTitle }
            if field == nil || field == .favicon || field == .url {
                if let image = tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url) { pill.icon.setImage(image) }
                else { pill.icon.setSymbol("globe", size: 13, scale: window?.backingScaleFactor ?? 2) }
            }
        }
        toolTip = group.tabs.map(\.displayTitle).joined(separator: " | ")
        refreshState()
        needsDisplay = true
    }

    func refreshState() { refreshState(selected: chrome.model.selectedTab) }

    func refreshState(selected: Tab?) {
        let index = pills.firstIndex { $0.tab === selected }
        let current = index != nil
        if current != isCurrent || index != selectedIndex {
            isCurrent = current
            selectedIndex = index
            needsDisplay = true
        }
        for (i, pill) in pills.enumerated() {
            pill.title.textColor = titleInk ?? (i == index ? ArcColor.titleSelected : ArcColor.title)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        update(nil)
    }

    // MARK: Geometry

    /// The slots' frames in this view, left to right (one per pill).
    var pillFrames: [NSRect] {
        let count = CGFloat(max(pills.count, 1))
        let inner = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        let width = (inner.width - Self.gap * (count - 1)) / count
        return pills.indices.map { index in
            NSRect(x: (inner.minX + CGFloat(index) * (width + Self.gap)).rounded(), y: inner.minY,
                   width: width.rounded(), height: inner.height)
        }
    }

    /// Where each pill is drawn: in its slot, or while one is dragged along the row, that one
    /// under the pointer and the others in order around the slot it would take.
    private var displayedFrames: [NSRect] {
        let slots = pillFrames
        guard let drag = pillDrag, slots.indices.contains(drag.index) else { return slots }
        var frames = slots
        let inner = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        let width = slots[drag.index].width
        frames[drag.index].origin.x = min(max(drag.x, inner.minX), inner.maxX - width).rounded()
        var slot = 0
        for index in pills.indices where index != drag.index {
            if slot == drag.slot { slot += 1 }
            frames[index] = slots[slot]
            slot += 1
        }
        return frames
    }

    /// The slot a pill dragged to `x` (its left edge) would take: the one its middle is over.
    private func slot(forPillAt x: CGFloat) -> Int {
        let slots = pillFrames
        guard let first = slots.first else { return 0 }
        let middle = x + first.width / 2
        return slots.firstIndex { middle < $0.maxX + Self.gap / 2 } ?? slots.count - 1
    }

    /// A pill wide enough for a title shows it; narrower ones center the favicon.
    private static func showsTitle(_ frame: NSRect) -> Bool { frame.width >= 84 }
    private static func showsClose(_ frame: NSRect) -> Bool { frame.width >= 96 }

    override func hoverChanged() {
        if !isHovered { hoveredIndex = nil }
        let frames = pillFrames
        if pillDrag == nil, let index = hoveredIndex, frames.indices.contains(index), Self.showsClose(frames[index]) {
            closeButton.isHidden = false
        } else {
            closeButton.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layoutPills(animated: false)
    }

    /// Places the pills. `animated`: the ones not under the pointer slide to their places.
    private func layoutPills(animated: Bool) {
        let frames = displayedFrames
        let radius = ArcMetrics.itemRadius - Self.inset
        let slides = animated && !Motion.reduceMotion && window != nil
        let duration = Motion.Duration.short + 0.03
        func move(_ layer: CALayer, to frame: CGRect, sliding: Bool) {
            let from = layer.presentation()?.position ?? layer.position
            layer.frame = frame
            guard sliding, from != layer.position else { return }
            let slide = Motion.basic("position", duration: duration)
            slide.fromValue = NSValue(point: from)
            slide.toValue = NSValue(point: layer.position)
            layer.add(slide, forKey: "kite.slide")
        }
        CATransaction.arcWithoutAnimation {
            for (index, (pill, frame)) in zip(pills, frames).enumerated() {
                let sliding = slides && index != pillDrag?.index
                pill.fill.bounds = CGRect(origin: .zero, size: frame.size)
                move(pill.fill, to: frame, sliding: sliding)
                pill.fill.cornerRadius = radius
                pill.fill.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: frame.size), cornerWidth: radius,
                                              cornerHeight: radius, transform: nil)
                let iconX = Self.showsTitle(frame) ? frame.minX + 8 : round(frame.midX - 8)
                move(pill.icon, to: CGRect(x: iconX, y: round(frame.midY - 8), width: 16, height: 16), sliding: sliding)
            }
        }
        for (index, (pill, frame)) in zip(pills, frames).enumerated() {
            let closes = index == hoveredIndex && !closeButton.isHidden
            pill.title.isHidden = !Self.showsTitle(frame)
            let x = frame.minX + 30
            let trailing: CGFloat = closes ? 26 : 8
            let titleFrame = NSRect(x: x, y: floor((bounds.height - 18) / 2) + 0.5, width: max(0, frame.maxX - trailing - x), height: 18)
            if slides, index != pillDrag?.index, pill.title.frame != titleFrame {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Motion.scaled(duration)
                    context.timingFunction = Motion.easeOut
                    pill.title.animator().frame = titleFrame
                }
            } else {
                pill.title.frame = titleFrame
            }
            if closes { closeButton.frame = NSRect(x: frame.maxX - 24, y: round(frame.midY - 10), width: 20, height: 20) }
        }
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = ArcMetrics.itemRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = ArcColor.splitWell.cgColor
        for (index, pill) in pills.enumerated() {
            let raised = isCurrent && index == selectedIndex
            let lifted = index == pillDrag?.index
            let fill: NSColor = raised ? (chrome.model.isPrivate ? ArcColor.privateTabCurrent : ArcColor.tabCurrent)
                : lifted ? ArcColor.splitPillHovered
                : index == pressedIndex ? ArcColor.itemPressed
                : index == hoveredIndex ? ArcColor.splitPillHovered : ArcColor.splitPill
            pill.fill.backgroundColor = fill.cgColor
            pill.icon.tint = ArcColor.muted.cgColor
            if raised || lifted {
                pill.fill.shadowColor = ArcColor.tabShadow.cgColor
                pill.fill.shadowOpacity = 1
                pill.fill.shadowRadius = lifted ? 4 : 1.5
                pill.fill.shadowOffset = CGSize(width: 0, height: lifted ? 2 : 1)
            } else {
                pill.fill.shadowOpacity = 0
            }
        }
    }

    // MARK: Mouse

    private func pillIndex(at point: NSPoint) -> Int? {
        let frames = pillFrames
        if let index = frames.firstIndex(where: { $0.insetBy(dx: -Self.gap / 2, dy: -Self.inset).contains(point) }) { return index }
        guard bounds.contains(point), !frames.isEmpty else { return nil }
        return point.x < frames[0].minX ? 0 : frames.count - 1
    }

    private func pillIndex(at event: NSEvent) -> Int? { pillIndex(at: convert(event.locationInWindow, from: nil)) }

    private func tab(at event: NSEvent) -> Tab? {
        pillIndex(at: event).flatMap { pills.indices.contains($0) ? pills[$0].tab : nil }
    }

    /// The pointer moved onto another pill (or off the row): its pane and the split's other
    /// panes get ready (Preconnect.hoverTab wakes or warms every sleeping one).
    private func hoveredTabChanged() {
        let tab = hoveredIndex.flatMap { pills.indices.contains($0) ? pills[$0].tab : nil }
        guard tab !== reportedHover else { return }
        if let previous = reportedHover { Preconnect.endTabHover(previous) }
        reportedHover = tab
        if let tab { Preconnect.hoverTab(tab, in: chrome.model) }
    }

    override func mouseMoved(with event: NSEvent) {
        guard isHovered, pillDrag == nil else { return }
        hoveredIndex = pillIndex(at: event)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hoveredIndex = pillIndex(at: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        mouseDownEvent = event
        optionPress = event.modifierFlags.contains(.option)
        guard !optionPress else { return }
        pressedIndex = pillIndex(at: event)
        if let tab = tab(at: event), tab !== chrome.model.selectedTab { chrome.select(tab) }
    }

    /// What a drag from a pill does, decided once it has moved 4 pt: sideways, the pill slides
    /// along the row; up or down (or with ⌥ held), the whole split goes.
    enum DragKind: Equatable { case pill, split }

    static func dragKind(dx: CGFloat, dy: CGFloat, option: Bool, panes: Int) -> DragKind {
        guard !option, panes > 1 else { return .split }
        return abs(dx) > abs(dy) ? .pill : .split
    }

    override func mouseDragged(with event: NSEvent) {
        if pillDrag != nil { pillDragged(to: event); return }
        guard let start = mouseDownEvent else { return }
        let a = start.locationInWindow, b = event.locationInWindow
        guard hypot(a.x - b.x, a.y - b.y) > 4, let index = pillIndex(at: start), pills.indices.contains(index) else { return }
        mouseDownEvent = nil
        pressedIndex = nil
        switch Self.dragKind(dx: b.x - a.x, dy: b.y - a.y, option: optionPress, panes: pills.count) {
        case .split:
            beginSplitDrag(with: start)
        case .pill:
            let grabbed = convert(a, from: nil).x - pillFrames[index].minX
            beginPillDrag(index, grab: grabbed)
            pillDragged(to: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if pillDrag != nil { endPillDrag(commit: true); return }
        let wasOption = optionPress && mouseDownEvent != nil
        mouseDownEvent = nil
        pressedIndex = nil
        optionPress = false
        if wasOption, bounds.contains(convert(event.locationInWindow, from: nil)) { chrome.endSplit(group) }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        pressedIndex = nil
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let tab = tab(at: event) { chrome.close(tab) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tab = tab(at: event) else { return nil }
        return chrome.contextMenu(for: tab)
    }

    // MARK: A pill along the row

    private func beginPillDrag(_ index: Int, grab: CGFloat) {
        pillDrag = PillDrag(index: index, grab: grab, x: pillFrames[index].minX, slot: index)
        pills[index].raise(true)
        closeButton.isHidden = true
        needsDisplay = true
    }

    /// The dragged pill follows the pointer along the row; the others make room. Pulled out of
    /// the row (up or down, past half a row), it becomes a drag of its tab alone.
    private func pillDragged(to event: NSEvent) {
        guard var drag = pillDrag, pills.indices.contains(drag.index) else { return }
        let point = convert(event.locationInWindow, from: nil)
        if abs(point.y - bounds.midY) > bounds.height / 2 + Self.pullOut, let tab = pills[drag.index].tab {
            let frame = displayedFrames[drag.index]
            endPillDrag(commit: false)
            beginPaneDrag(tab, frame: frame, event: event)
            return
        }
        drag.x = point.x - drag.grab
        let slot = slot(forPillAt: drag.x)
        let moved = slot != drag.slot
        drag.slot = slot
        pillDrag = drag
        layoutPills(animated: moved)
        if moved { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    /// How far past the row's edge a pill dragged along it is pulled out.
    static let pullOut: CGFloat = 12

    /// The pill is let go: with `commit`, the panes take the order the row shows (the page follows).
    private func endPillDrag(commit: Bool) {
        guard let drag = pillDrag else { return }
        let tab = pills.indices.contains(drag.index) ? pills[drag.index].tab : nil
        if pills.indices.contains(drag.index) { pills[drag.index].raise(false) }
        pillDrag = nil
        needsDisplay = true
        if commit, let tab, drag.slot != drag.index, let order = group.tabs.firstIndex(where: { $0 === tab }) {
            // `pills` follow `shownTabs`: with every pane shown, slot = place in reading order.
            chrome.controller.splits.reorder(tab, to: order + drag.slot - drag.index)
        }
        layoutPills(animated: true)
        hoverChanged()
    }

    /// A pill pulled out of the row: its tab is dragged alone (and leaves the split where it lands
    /// in the list; on the page it moves within the split).
    private func beginPaneDrag(_ tab: Tab, frame: NSRect, event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(tab.id.uuidString, forType: .arcTab)
        if let url = tab.url { item.setString(url.absoluteString, forType: .URL) }
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(frame, contents: image(of: frame))
        isDragSource = true
        chrome.paneDragBegan(tab)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    // MARK: The whole split

    private func beginSplitDrag(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(group.id.uuidString, forType: .arcSplit)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let wasHovered = hoveredIndex
        hoveredIndex = nil
        layoutSubtreeIfNeeded()
        dragging.setDraggingFrame(bounds, contents: image(of: bounds))
        hoveredIndex = wasHovered
        isDragSource = true
        optionPress = false
        chrome.splitDragBegan(group)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    private func image(of rect: NSRect) -> NSImage {
        let image = NSImage(size: rect.size)
        if let rep = bitmapImageRepForCachingDisplay(in: rect) {
            cacheDisplay(in: rect, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // A whole split only moves within this window's sidebar.
        if chrome.draggingSplit === group { return context == .withinApplication ? .move : [] }
        return context == .withinApplication ? [.move, .copy] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDragSource = false
        chrome.dragEnded()
    }

    // MARK: Tests and shots

    /// Puts the pointer over a pill as a hover would.
    func testHover(_ index: Int?) {
        setHovered(index != nil)
        hoveredIndex = index
        layoutSubtreeIfNeeded()
    }

    var testPillTitles: [String] { pills.map { $0.title.isHidden ? "" : $0.title.stringValue } }
    /// The tabs of the pills, left to right.
    var testPillTabs: [Tab] { pills.compactMap(\.tab) }
    /// Where the pills are drawn now (a pill being dragged: under the pointer).
    var testDisplayedFrames: [NSRect] { displayedFrames }

    /// Picks up pill `index` and drags it along the row to `x` (this view's coordinates; the pill's
    /// grab point), as the mouse would.
    func testDragPill(_ index: Int, to x: CGFloat) {
        guard pills.indices.contains(index) else { return }
        if pillDrag == nil { beginPillDrag(index, grab: pillFrames[index].width / 2) }
        guard var drag = pillDrag else { return }
        drag.x = x - drag.grab
        drag.slot = slot(forPillAt: drag.x)
        pillDrag = drag
        layoutPills(animated: false)
    }

    var testDraggedSlot: Int? { pillDrag?.slot }

    /// Lets the dragged pill go.
    func testDropPill() { endPillDrag(commit: true) }
    /// Puts the dragged pill back without a change (shots).
    func testCancelPill() { endPillDrag(commit: false) }
}
