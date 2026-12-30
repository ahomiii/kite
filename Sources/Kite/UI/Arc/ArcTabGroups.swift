import AppKit

// Tab groups in Arc's sidebar (Kite's "Vertical" layout): the same groups as
// the Brave strip (Model/TabGroups.swift: name, color, collapse, saved in the
// session), shown among a space's Today tabs as one card in Ardia's layout (ardia-ui
// `sidebar/group_list.rs`): a 16 % wash of the group tint inside a 0.5 pt hairline of it at 30 %,
// a header row (Ardia's folder icon, open while the group is, a medium-weight name and a
// half-opacity chevron) with the group's tabs indented 16 pt under it. Collapsed, the card
// keeps only the selected tab (or is the header alone); hovering a collapsed header
// opens a flyout beside the sidebar with "New" and the group's tabs (ArcGroupFlyout.swift).
//
// Groups and spaces: a group belongs to the space its tabs are in. Every group
// operation acts on the current space's Today tabs (`currentSpace.tabs`), a tab
// moved to another space leaves its group (`BrowserModel.move(_:toSpaceAt:)`),
// and each space's list only shows groups whose tabs it holds, so switching
// spaces never mixes groups. Pinned tabs are never grouped (Arc's folders
// group them); grouping a pinned tab unpins it first (Chromium's rule).

extension NSPasteboard.PasteboardType {
    /// A tab group's chip dragged in Kite's Arc sidebar (value: the group's UUID).
    static let arcGroup = NSPasteboard.PasteboardType("local.kite.arc.group")
}

/// A top-level entry of a space's Today list.
enum ArcTodayItem {
    case tab(Tab)
    case group(TabGroup, [Tab])
}

enum ArcGroupMetrics {
    /// The header row (group icon, bold name, chevron): as tall as a tab row. A collapsed group
    /// without the selected tab is this row alone.
    static let headerHeight: CGFloat = ArcMetrics.rowHeight
    /// Collapsed, nothing under the header: the header, then the list's 5 pt row gap.
    static let headerAdvance: CGFloat = ArcMetrics.rowPitch
    /// From the header to the group's first tab.
    static let headerGap: CGFloat = 1
    /// The group's tabs sit this far in from the card's right edge (Ardia's `GROUP_INSET`). The
    /// header's hover fill keeps the same distance from the edges.
    static let inset: CGFloat = 3
    /// The group's tabs start this far right of the card's left edge (Dia's indent): their
    /// favicons sit a step right of the group icon.
    static let indent: CGFloat = 16
    /// Below the last tab, inside the card (Ardia: the inset less the hairline).
    static let bottomPadding: CGFloat = inset - outlineWidth
    /// The card's corners (Ardia's `group_radius`: the card radius, 12 pt).
    static let containerRadius: CGFloat = 12
    /// The card's hairline (Ardia's `GROUP_BORDER`).
    static let outlineWidth: CGFloat = 0.5
    /// A drag left of this (from the row's edge) leaves the group at its end.
    static let gutter: CGFloat = 16
    /// Collapse / expand: Brave's group animation (200 ms ease-out).
    static let collapseDuration: TimeInterval = 0.2

    /// Ardia's `TINT_WASH` and `TINT_HOVER`: the card's fill and hairline opacities of the tint.
    static let washOpacity: CGFloat = 0.16
    static let strokeOpacity: CGFloat = 0.3

    /// The card's fill and hairline (Ardia's `group_surface`): the tint at 16 % and 30 %, the
    /// sidebar's neutral wash for "Neutral", nothing for "None".
    @MainActor static func surface(_ group: TabGroup) -> (fill: CGColor?, stroke: CGColor?) {
        switch group.surface {
        case .none: return (nil, nil)
        case .neutral:
            // A tall card lies on light and dark ground at once: one gray that shows on both.
            if NSAppearance.currentDrawing().arcIsOnGlass { return (CGColor(gray: 0.5, alpha: 0.16), CGColor(gray: 0.5, alpha: 0.24)) }
            return (ArcColor.itemBackground.cgColor, ArcColor.itemPressed.cgColor)
        case .color:
            let tint = NSColor(srgbHex: group.color.ardiaHex)
            return (tint.withAlphaComponent(washOpacity).cgColor, tint.withAlphaComponent(strokeOpacity).cgColor)
        }
    }

    /// The header title (Ardia's `group_title_color`): white in dark, black at 85 % in light.
    static func titleColor(dark: Bool) -> NSColor {
        dark ? .white : NSColor.black.withAlphaComponent(217.0 / 255)
    }

    /// The sidebar behind the folder icon, for its outline's contrast.
    static func backdrop(dark: Bool) -> NSColor {
        NSColor(srgbHex: dark ? 0x1F1F22 : 0xECECEF)
    }

    /// The folder's colors: its tint, or the neutral greys for a Neutral or None group.
    @MainActor static func folderPalette(_ group: TabGroup, dark: Bool) -> ArcFolderPalette {
        palettes.palette(tint: group.surface == .color ? group.color.ardiaHex : nil, dark: dark)
    }

    @MainActor private static var palettes = PaletteCache()

    @MainActor private struct PaletteCache {
        private var cache: [String: ArcFolderPalette] = [:]
        mutating func palette(tint: UInt32?, dark: Bool) -> ArcFolderPalette {
            let key = "\(tint.map(String.init) ?? "-")\(dark)"
            if let found = cache[key] { return found }
            let made = ArcFolderPalette.make(tint: tint, dark: dark, backdrop: ArcGroupMetrics.backdrop(dark: dark))
            cache[key] = made
            return made
        }
    }
}

// MARK: - Model helpers

extension BrowserModel {
    /// Files `tab` into `group` (current space) at `index` among the group's
    /// tabs: the Arc sidebar's drop into a group. A pinned tab or favorite
    /// becomes a Today tab first.
    func arcMove(_ tab: Tab, toGroup group: TabGroup, index: Int) {
        let space = currentSpace
        guard groups.contains(where: { $0 === group }) else { return }
        undoNote("Add Tab to Group")
        let members = space.tabs.filter { $0.groupID == group.id && $0 !== tab }
        var list = space.tabs.filter { $0 !== tab }
        let target: Int
        if members.isEmpty {
            target = min(space.tabs.firstIndex(of: tab) ?? 0, list.count)
        } else if index < members.count, let i = list.firstIndex(of: members[max(0, index)]) {
            target = i
        } else {
            target = (list.lastIndex(of: members[members.count - 1]) ?? list.count - 1) + 1
        }
        if tab.kind == .normal, space.tabs.contains(tab) {
            tab.groupID = group.id
            list.insert(tab, at: target)
            space.tabs = list
            pruneGroups()
            groupsDidChange()
        } else {
            // Membership first: the move's `.structure` event must see a contiguous group.
            tab.groupID = group.id
            move(tab, to: .tabs, index: target)
        }
    }

    /// Moves `tab` to `index` of the current space's Today tabs (counted without
    /// it), outside any group (a drop between groups or ungrouped tabs).
    func arcMoveToToday(_ tab: Tab, index: Int) {
        undoNote(tab.kind == .normal ? (tab.groupID != nil ? "Remove from Group" : "Move Tab") : "Unpin Tab")
        let had = tab.groupID != nil
        tab.groupID = nil
        move(tab, to: .tabs, index: index)
        if had {
            pruneGroups()
            groupsDidChange()
        }
    }

    /// "New Tab in Group" (the group menu, the flyout's "New"): an empty tab at the end of the
    /// group, selected. A collapsed group stays collapsed and shows it (Dia).
    @discardableResult
    func arcNewTab(in group: TabGroup) -> Tab {
        let tab = newTab(url: nil, select: false)
        arcMove(tab, toGroup: group, index: tabs(in: group).count)
        select(tab)
        return tab
    }
}

// MARK: - Header row

/// A group's header row, at the top of its card (Dia's group header): the stacked-cards icon in
/// the group color, the bold name and a small chevron (› collapsed, ⌄ open). Under the pointer
/// the row lights up and shows ✕ (close the group); over a collapsed group the flyout beside the
/// sidebar lists "New" and the group's tabs. Click toggles collapse, double-click renames in
/// place, dragging moves the whole group, right-click opens the group menu (TabGroupMenu.swift).
final class ArcGroupHeaderView: ArcHoverView, NSDraggingSource {
    let group: TabGroup
    let space: Space
    unowned let chrome: ArcChrome
    let chip = ArcGroupChipView()
    let closeButton = ArcGroupButton(symbol: "xmark", size: 11, weight: .bold)
    /// The hover wash, inside the card's rounded corners.
    private let wash = CALayer()
    private var mouseDownEvent: NSEvent?
    /// A dragged tab would land in this group.
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true; updateControls() } } }
    /// The header is the whole card (collapsed, the selected tab not in it): the hover fills the card.
    var isAlone = true { didSet { if isAlone != oldValue { needsLayout = true; needsDisplay = true } } }
    /// Tabs in this space (read by VoiceOver).
    private(set) var tabCount = 0

    init(group: TabGroup, space: Space, chrome: ArcChrome) {
        self.group = group
        self.space = space
        self.chrome = chrome
        super.init(frame: .zero)
        wash.cornerCurve = .continuous
        wash.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull()]
        layer?.addSublayer(wash)
        addSubview(chip)
        closeButton.cornerRadius = 6
        closeButton.tintColor = ArcColor.muted
        closeButton.setAccessibilityLabel("Close Group")
        closeButton.toolTip = "Close Group"
        closeButton.onClick = { [unowned self] in
            self.chrome.groupFlyout.hide()
            TabGroupActions.closeGroup(self.group, in: self.chrome.controller)
        }
        closeButton.alphaValue = 0
        addSubview(closeButton)
        chip.onPress = { [unowned self] in self.toggle() }
        chip.onEdit = { [unowned self] in self.chrome.renameGroup(self.group) }
        chip.onShowMenu = { [unowned self] in
            let menu = self.chrome.groupMenu(for: self.group)
            menu.popUp(positioning: nil, at: NSPoint(x: self.chip.frame.minX, y: self.chip.frame.maxY + 4), in: self)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// What the row shows, as of the last `update(count:)`.
    private struct Shown: Equatable {
        var title: String
        var color: TabGroupColor
        var isCollapsed: Bool
        var count: Int
        var scale: CGFloat
        var surface: TabGroupSurface
        var icon: String?
        var showsSelected: Bool
    }
    private var shown: Shown?
    private func current(count: Int) -> Shown {
        Shown(title: group.title, color: group.color, isCollapsed: group.isCollapsed, count: count,
              scale: window?.backingScaleFactor ?? 2, surface: group.surface, icon: group.icon,
              showsSelected: chrome.model.selectedTab?.groupID == group.id)
    }

    /// `update(count:)` when something it shows changed (every tab opened, closed or moved asks).
    func updateIfNeeded(count tabs: Int) {
        if current(count: tabs) != shown { update(count: tabs) }
    }

    /// Leaving the window resets the hover without a redraw: the next reload redraws.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shown = nil
    }

    /// Re-reads name, color, collapse state and tab count.
    func update(count tabs: Int) {
        shown = current(count: tabs)
        tabCount = tabs
        chip.update(group: group, count: tabs, showsSelected: shown?.showsSelected ?? false)
        needsLayout = true
        needsDisplay = true
    }

    func update() { update(count: space.tabs.filter { $0.groupID == group.id }.count) }

    /// ✕ shows (under the pointer).
    var showsClose: Bool { closeButton.alphaValue > 0 }

    override func layout() {
        super.layout()
        let h = bounds.height
        // ✕ where a tab row has its own.
        closeButton.frame = NSRect(x: bounds.width - 30, y: (h - 24) / 2, width: 24, height: 24)
        chip.frame = NSRect(x: 0, y: 0, width: min(chip.preferredWidth, max(ArcGroupChipView.textX, bounds.width - 34)), height: h)
        let nameX = ArcGroupChipView.textX - 4
        nameField?.frame = NSRect(x: nameX, y: (h - 22) / 2, width: max(40, bounds.width - nameX - 10), height: 22)
        CATransaction.arcWithoutAnimation {
            if isAlone {
                // The card is this row: the hover fills it, inside the outline.
                let line = ArcGroupMetrics.outlineWidth
                wash.frame = bounds.insetBy(dx: line, dy: line)
                wash.cornerRadius = ArcGroupMetrics.containerRadius - line
            } else {
                // Concentric with the card's top corners, centered on the row, the list's gap above the first tab.
                let inset = ArcGroupMetrics.inset
                wash.frame = bounds.insetBy(dx: inset, dy: inset)
                wash.cornerRadius = ArcMetrics.itemRadius
            }
        }
    }

    override func hoverChanged() {
        super.hoverChanged()
        updateControls()
        chrome.groupFlyout.headerHoverChanged(self)
    }

    override func updateLayer() {
        wash.backgroundColor = isDropTarget ? ArcColor.dragHint.cgColor
            : isPressed ? ArcColor.itemPressed.cgColor : isHovered ? ArcColor.itemHovered.cgColor : nil
    }

    /// ✕ appears with the pointer (as on a tab row); it stays pressable for VoiceOver.
    private func updateControls() {
        let controls: CGFloat = isHovered && !isDropTarget && nameField == nil ? 1 : 0
        if closeButton.alphaValue != controls {
            if Motion.reduceMotion || window == nil {
                closeButton.alphaValue = controls
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.12
                    closeButton.animator().alphaValue = controls
                }
            }
        }
    }

    private func toggle() {
        chrome.groupFlyout.hide()
        chrome.model.setCollapsed(group, !group.isCollapsed)
    }

    // MARK: Rename in place

    private(set) var nameField: TabGroupNameField?

    func beginRename() {
        guard nameField == nil else { return }
        chrome.groupFlyout.hide()
        let field = TabGroupNameField(group.title, font: ArcGroupChipView.font, ink: ArcColor.titleSelected, ground: ArcColor.tabCurrent)
        field.onEnd = { [weak self] name in
            guard let self else { return }
            self.nameField = nil
            self.chip.hidesName = false
            self.updateControls()
            if let name { self.chrome.model.renameGroup(self.group, to: name) }
            self.chrome.restoreWebFocus()
        }
        nameField = field
        chip.hidesName = true
        addSubview(field)
        layout()
        updateControls()
        field.begin()
    }

    // MARK: Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // ✕ only takes clicks while it shows.
        if let hit = super.hitTest(point), hit === closeButton, closeButton.alphaValue == 0 { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        mouseDownEvent = event
        setPressed(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent else { return }
        let a = start.locationInWindow, b = event.locationInWindow
        guard hypot(a.x - b.x, a.y - b.y) > 4 else { return }
        mouseDownEvent = nil
        setPressed(false)
        chrome.groupFlyout.hide()
        beginDrag(with: start)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownEvent != nil else { return }
        mouseDownEvent = nil
        setPressed(false)
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount == 2 {
            // The first click of the double-click toggled it: undo, then rename.
            toggle()
            beginRename()
        } else {
            toggle()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        chrome.groupFlyout.hide()
        return chrome.groupMenu(for: group)
    }

    // MARK: Drag source (the whole group)

    private func beginDrag(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(group.id.uuidString, forType: .arcGroup)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(bounds, contents: snapshot())
        chrome.groupDragBegan(group)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    private func snapshot() -> NSImage {
        let wasHovered = isHovered
        setHovered(false)
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            image.addRepresentation(rep)
        }
        setHovered(wasHovered)
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        chrome.groupDragEnded()
    }
}

/// The group icon, the name and the chevron, lined up with an ungrouped tab's favicon and title
/// (Ardia's group header): the folder icon in the group's palette (or the group's own symbol), the
/// name in medium weight, and a small chevron at half the title's opacity right after it.
/// It is the group's accessibility element (a button: press toggles collapse).
final class ArcGroupChipView: NSView {
    private let folder = ArcFolderIconLayer()
    private let symbolIcon = ArcIconLayer()
    private let chevron = CAShapeLayer()
    private let label = NSTextField(labelWithString: "")
    var onPress: (() -> Void)?
    var onEdit: (() -> Void)?
    var onShowMenu: (() -> Void)?
    private var collapsed = false
    private var group: TabGroup?
    private var symbolName: String?
    private var textWidth: CGFloat = 0
    /// The name is being edited over it.
    var hidesName = false { didSet { label.isHidden = hidesName || label.stringValue.isEmpty; chevron.isHidden = hidesName } }
    /// Medium weight at a tab title's size (Ardia's `group_title`).
    static let font = NSFont.systemFont(ofSize: 14, weight: .medium)
    /// The group icon: in a tab row's favicon slot (`ArcTabRowView`: 16 pt at 10).
    static let iconCenterX: CGFloat = 18
    /// Where an ungrouped tab's title starts (the label's own 2 pt inset included).
    static let textX: CGFloat = 36
    /// The chevron (Ardia's 10 pt `CHEVRON_BOX`): this far after the name.
    static let chevronGap: CGFloat = 6
    static let chevronBox: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for layer in [folder, symbolIcon, chevron] as [CALayer] {
            self.layer?.addSublayer(layer)
            layer.actions = ["contents": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(),
                             "hidden": NSNull(), "strokeColor": NSNull()]
        }
        // Ardia's CHEVRON_DOWN: "M1.7 3.4 5 6.7l3.3-3.3" in a 10 × 10 box, 1.35 pt, round caps. This
        // view is flipped, so its layers draw with y growing downward, as Ardia's SVG does.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 1.7, y: 3.4))
        path.addLine(to: CGPoint(x: 5, y: 6.7))
        path.addLine(to: CGPoint(x: 8.3, y: 3.4))
        chevron.path = path
        chevron.fillColor = nil
        chevron.lineWidth = 1.35
        chevron.lineCap = .round
        chevron.lineJoin = .round
        chevron.bounds = CGRect(x: 0, y: 0, width: Self.chevronBox, height: Self.chevronBox)
        label.font = Self.font
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    // Mouse goes to the header row (click, double-click, drag).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Icon + name + chevron (an unnamed group: the icon and the chevron).
    var preferredWidth: CGFloat {
        Self.textX + (textWidth == 0 ? 0 : ceil(textWidth) + Self.chevronGap) + Self.chevronBox + 6
    }

    var displayedName: String { label.stringValue }
    /// The chevron points down (open).
    var chevronOpen: Bool { !collapsed }
    /// The folder icon's openness (1 open, 0 closed, 0.3 ajar).
    var folderOpenness: CGFloat { folder.openness }
    /// The group's own symbol replaces the folder.
    var showsSymbol: Bool { !symbolIcon.isHidden }

    /// `showsSelected`: a collapsed group still shows its selected tab, so its folder is ajar (Ardia).
    func update(group: TabGroup, count: Int, showsSelected: Bool = false) {
        self.group = group
        label.stringValue = group.title
        textWidth = group.title.isEmpty ? 0 : (group.title as NSString).size(withAttributes: [.font: Self.font]).width
        label.isHidden = hidesName || group.title.isEmpty
        let wasCollapsed = collapsed
        collapsed = group.isCollapsed
        let animated = window != nil && wasCollapsed != collapsed
        folder.setOpenness(collapsed ? (showsSelected ? ArcFolderIconLayer.ajar : 0) : 1, animated: window != nil)
        if group.icon != symbolName {
            symbolName = group.icon
            setSymbol()
        }
        let name = group.title.isEmpty ? "Unnamed group" : group.title
        setAccessibilityLabel("\(name), \(count) tab\(count == 1 ? "" : "s"), \(group.isCollapsed ? "collapsed" : "expanded")")
        setAccessibilityHelp("Press to \(group.isCollapsed ? "expand" : "collapse"); Group Options for color and actions")
        if accessibilityCustomActions()?.isEmpty ?? true {
            setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Rename Group") { [weak self] in self?.onEdit?(); return true },
                NSAccessibilityCustomAction(name: "Group Options") { [weak self] in self?.onShowMenu?(); return true },
            ])
        }
        rotateChevron(animated: animated)
        needsLayout = true
        needsDisplay = true
    }

    private func setSymbol() {
        let custom = symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil ? $0 : nil }
        symbolIcon.isHidden = custom == nil
        folder.isHidden = custom != nil
        if let custom { symbolIcon.setSymbol(custom, size: 13, weight: .medium, scale: window?.backingScaleFactor ?? 2) }
    }

    /// ⌄ open, › collapsed (Ardia turns the down chevron a quarter turn back); turns with the collapse.
    private func rotateChevron(animated: Bool) {
        // A quarter turn back (Ardia's `turns(-0.25)`): ⌄ becomes ›.
        let angle: CGFloat = collapsed ? -.pi / 2 : 0
        let transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        let from = chevron.presentation()?.transform ?? chevron.transform
        chevron.transform = transform
        guard animated, !Motion.reduceMotion else { return }
        let turn = Motion.basic("transform", duration: ArcGroupMetrics.collapseDuration, curve: CAMediaTimingFunction(name: .easeOut))
        turn.fromValue = NSValue(caTransform3D: from)
        turn.toValue = NSValue(caTransform3D: transform)
        chevron.add(turn, forKey: "turn")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for layer in [folder, chevron] as [CALayer] { layer.contentsScale = scale }
        setSymbol()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let labelHeight: CGFloat = 18
        let textEnd = Self.textX + (textWidth == 0 ? 0 : ceil(textWidth) + Self.chevronGap)
        let chevronX = min(textEnd, max(Self.textX, bounds.width - Self.chevronBox - 6))
        label.frame = NSRect(x: Self.textX - 2, y: floor((h - labelHeight) / 2) + 0.5,
                             width: max(0, chevronX - Self.chevronGap - Self.textX + 4), height: labelHeight)
        CATransaction.arcWithoutAnimation {
            let iconFrame = CGRect(x: Self.iconCenterX - 8, y: (h - 16) / 2, width: 16, height: 16)
            folder.frame = iconFrame
            symbolIcon.frame = iconFrame
            chevron.position = CGPoint(x: chevronX + Self.chevronBox / 2, y: h / 2 + 0.5)
        }
    }

    override func updateLayer() {
        let dark = isDarkAppearance
        let title = ArcGroupMetrics.titleColor(dark: dark)
        label.textColor = title
        chevron.strokeColor = title.withAlphaComponent(title.alphaComponent * 0.5).cgColor
        guard let group else { return }
        folder.palette = ArcGroupMetrics.folderPalette(group, dark: dark)
        symbolIcon.tint = group.surface == .color ? ArcGroupMetrics.folderPalette(group, dark: dark).stroke.cgColor : title.cgColor
    }

    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
    override func accessibilityPerformShowMenu() -> Bool { onShowMenu?(); return true }
}

/// ✕ on a group header: an Arc icon button that VoiceOver can press.
final class ArcGroupButton: ArcIconButton {
    override init(symbol name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) {
        super.init(symbol: name, size: size, weight: weight)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// The group's card (Ardia's `group_box`): the tint at 16 % behind its header and tabs inside a
/// 0.5 pt hairline of it at 30 %, 12 pt corners.
final class ArcGroupContainerView: NSView {
    private struct Look: Equatable { var color: TabGroupColor; var surface: TabGroupSurface }
    private var look: Look
    private(set) var group: TabGroup

    init(group: TabGroup) {
        self.group = group
        look = Look(color: group.color, surface: group.surface)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Re-reads the group's color and style (`group`: the model's object for this id, which undo may replace).
    func update(_ group: TabGroup) {
        self.group = group
        let now = Look(color: group.color, surface: group.surface)
        if now != look { look = now; needsDisplay = true }
    }

    override func updateLayer() {
        guard let layer else { return }
        let surface = ArcGroupMetrics.surface(group)
        layer.backgroundColor = surface.fill
        layer.borderColor = surface.stroke
        layer.borderWidth = surface.stroke == nil ? 0 : ArcGroupMetrics.outlineWidth
        layer.cornerRadius = ArcGroupMetrics.containerRadius
        layer.cornerCurve = .continuous
    }
}

// MARK: - Chrome: menus, drags

extension ArcChrome: TabGroupChrome {
    func renameGroup(_ group: TabGroup) {
        guard let spaceView = sidebar.currentSpace, let header = spaceView.groupHeader(for: group), !header.isHidden else { return }
        spaceView.scrollToVisible(header)
        header.beginRename()
    }

    func newTab(in group: TabGroup) {
        guard model.groups.contains(where: { $0 === group }) else { return }
        clearMultiSelection()
        model.arcNewTab(in: group)
        focusAddressBar()
    }

    /// Groups `tabs` (Today tabs of the current space); its name can be typed at once.
    func newGroup(with tabs: [Tab]) {
        let tabs = tabs.filter { model.contains($0) }
        guard !tabs.isEmpty else { return }
        let group = model.createGroup(with: tabs)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.model.groups.contains(where: { $0 === group }) else { return }
            self.sidebar.currentSpace?.layoutRows(animated: false)
            self.renameGroup(group)
        }
    }

    /// Context-menu entries for a Today tab: Add Tab to (New) Group, Remove from Group.
    func groupMenuItems(for tab: Tab) -> [NSMenuItem] {
        guard tab.kind == .normal else { return [] }
        var items: [NSMenuItem] = []
        let others = model.liveGroups.filter { $0.id != tab.groupID && $0.agentClient == nil }
        let newGroup = { [weak self] in
            guard let self, self.model.contains(tab) else { return }
            if tab.groupID != nil { self.model.removeFromGroup(tab) }
            self.newGroup(with: [tab])
        }
        if others.isEmpty {
            items.append(ArcMenuItem("Add Tab to New Group", handler: newGroup))
        } else {
            let item = NSMenuItem(title: "Add Tab to Group", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(ArcMenuItem("New Group", handler: newGroup))
            sub.addItem(.separator())
            for group in others {
                let entry = ArcMenuItem(TabGroupActions.displayName(group, in: model)) { [weak self] in
                    guard let self, self.model.contains(tab), self.model.groups.contains(where: { $0 === group }) else { return }
                    self.model.add(tab, to: group)
                }
                entry.image = TabGroupActions.dot(group.color)
                sub.addItem(entry)
            }
            item.submenu = sub
            items.append(item)
        }
        if model.group(for: tab) != nil {
            items.append(ArcMenuItem("Remove from Group") { [weak self] in
                guard let self, self.model.contains(tab) else { return }
                self.model.removeFromGroup(tab)
            })
        }
        return items
    }

    // MARK: Group drag

    func groupDragBegan(_ group: TabGroup) {
        sidebar.setDragHiddenGroup(group.id)
    }

    func groupDragEnded() {
        sidebar.setDragHiddenGroup(nil)
        overlayMayHide()
    }

    /// Drops a group at `index` of the Today tabs (counted without the group's
    /// own tabs). A group from another window moves here with its tabs.
    @discardableResult
    func moveGroup(_ group: TabGroup, toTodayIndex index: Int) -> Bool {
        if model.groups.contains(where: { $0 === group }) {
            model.moveGroup(group, toIndex: index)
            return true
        }
        guard let app = NSApp.delegate as? AppDelegate,
              let source = app.windows.first(where: { $0.model.groups.contains { $0 === group } }) else { return false }
        TabGroupActions.moveGroup(group, from: source, to: controller, at: index)
        return true
    }

    /// The group a drag carries (this window's or another's).
    func draggedGroup(id: UUID) -> TabGroup? {
        if let group = model.group(id: id) { return group }
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        for window in app.windows where window !== controller && BraveTearOff.canMove(from: window.model, to: model) {
            if let group = window.model.group(id: id) { return group }
        }
        return nil
    }
}
