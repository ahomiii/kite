import AppKit

/// The horizontal tab strip in the title bar (Brave spec §1). One view, tabs are layers laid out by frame; one tracking area
/// for the whole strip. Widths follow Chromium: 248 pt views overlapping 2 pt,
/// shrinking evenly to the minimums, then scrolling. Inserts, closes, reorders
/// and group collapses animate with implicit CA animations (no timers). Tab
/// groups draw a colored header chip before their first tab and an underline
/// below their tabs; a tab dragged to a group's edge joins or leaves it by
/// position (Chromium's rule), and dragging the chip moves the whole group.
/// Dragging a tab (or a chip) off the strip tears it into a new window;
/// dropping that window's tab (or group) on another strip attaches it there.
@MainActor
final class BraveTabStrip: NSView {
    unowned let chrome: BraveChrome
    private var controller: BrowserWindowController { chrome.controller }
    private var model: BrowserModel { chrome.controller.model }
    var palette: BravePalette { didSet { colorsDirty = true; needsDisplay = true } }
    private var style: ChromiumStyle { palette.style }

    // Metrics (spec §1.1).
    static let height: CGFloat = 40
    private let standardWidth: CGFloat = 248
    private let pinnedWidth: CGFloat = 38
    private let overlap: CGFloat = 2
    private let minInactiveWidth: CGFloat = 34
    private let minActiveWidth: CGFloat = 52
    /// How far (pt) a dragged tab must leave the strip vertically to tear off.
    static let detachDistance: CGFloat = 30

    /// Space for the traffic lights (0 in full screen).
    var leadingInset: CGFloat = 89 { didSet { if leadingInset != oldValue { layoutTabs(animated: false) } } }

    private let tabsLayer = CALayer()     // clips and scrolls the tabs
    private(set) var order: [Tab] = []
    private(set) var layers: [UUID: BraveTabLayer] = [:]
    private var closing: [CALayer] = []
    private(set) var headers: [UUID: BraveGroupHeaderLayer] = [:]
    private var underlines: [UUID: CALayer] = [:]
    /// A split view's tabs share one rounded band behind them (by split group id).
    private var splitBands: [UUID: CALayer] = [:]
    /// The band behind a split's tabs in strip coordinates (tests, shots).
    func splitBandFrame(_ id: UUID) -> CGRect? {
        splitBands[id].map { $0.frame.offsetBy(dx: tabsStart - scrollOffset, dy: 0) }
    }
    /// A group's underline frame in strip coordinates (tests).
    func underlineFrame(_ id: UUID) -> CGRect? {
        underlines[id].map { $0.frame.offsetBy(dx: tabsStart - scrollOffset, dy: 0) }
    }
    private var colors: BraveTabColors?
    private var colorsDirty = true
    private var scrollOffset: CGFloat = 0
    private var contentWidth: CGFloat = 0
    private var widestTab: CGFloat = 0
    private(set) weak var keyboardTab: Tab?
    private var hovered: BraveTabLayer?
    private var hoveredHeader: BraveGroupHeaderLayer?
    /// Chromium keeps tab widths while you close tabs with the mouse, until it leaves the strip.
    private var frozenWidth: CGFloat?
    let newTabButton: BraveButton
    /// Anchor view for the hover card (panels need an NSView).
    private let hoverAnchor = NSView()
    private var hoverWork: DispatchWorkItem?
    private var hoverCardVisible = false

    // Drag state
    private weak var middlePressedTab: BraveTabLayer?
    private var mouseDownTab: BraveTabLayer?
    private var mouseDownHeader: BraveGroupHeaderLayer?
    private var mouseDownPoint = NSPoint.zero
    private var mouseDownPart: Part = .none
    private(set) var dragging: BraveTabLayer?
    private var dragOffset: CGFloat = 0
    private var dragOrder: [Tab] = []
    /// Group chip being dragged (the whole group moves), and the drag's x offset.
    private(set) var draggingGroup: UUID?
    private var groupDragOffset: CGFloat = 0
    /// Where the dragged group would land: index into the current space's tabs
    /// counted without the group's own tabs.
    private(set) var groupDragIndex = 0
    /// Tear-off in progress (the dragged window follows the mouse): `TabDragSession`.
    var detached: BrowserWindowController? { TabDragSession.current?.draggedWindow }

    private enum Part { case none, body, close, audio }

    init(chrome: BraveChrome) {
        self.chrome = chrome
        palette = chrome.palette
        newTabButton = BraveButton(icon: .plus, iconSize: 16, palette: chrome.palette, label: "New Tab")
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        tabsLayer.masksToBounds = true
        tabsLayer.actions = BraveButton.noActions
        layer?.addSublayer(tabsLayer)
        newTabButton.hoverColor = \.stripButtonHover
        newTabButton.iconColor = \.stripIcon
        addSubview(newTabButton)
        newTabButton.onClick = { [weak self] _ in self?.chrome.newTabRequested() }
        hoverAnchor.frame = .zero
        addSubview(hoverAnchor)
        registerForDraggedTypes([.URL, .fileURL])
        focusRingType = .exterior
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    /// Keyboard navigation only (Full Keyboard Access, Tab): a click leaves the focus in the
    /// page, so Space and typing go on reaching it after a tab is clicked (Chromium).
    override var acceptsFirstResponder: Bool { order.contains(where: isKeyboardTab) && !KeyboardFocus.isMouseDown }
    override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled && super.canBecomeKeyView }

    private func isKeyboardTab(_ tab: Tab) -> Bool { tab.agentClient == nil && !isCollapsed(tab) }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        resetKeyboardTab()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        keyboardTab = nil
        noteFocusRingMaskChanged()
        return true
    }

    private func resetKeyboardTab() {
        keyboardTab = model.selectedTab.flatMap { isKeyboardTab($0) && order.contains($0) ? $0 : nil }
            ?? order.first(where: isKeyboardTab)
        noteFocusRingMaskChanged()
    }

    override var focusRingMaskBounds: NSRect {
        guard let keyboardTab, let rect = frame(of: keyboardTab) else { return .zero }
        return rect.insetBy(dx: 4, dy: 5)
    }

    override func drawFocusRingMask() {
        NSBezierPath(rect: NSRect(x: tabsStart, y: 0, width: max(0, tabsEnd - tabsStart), height: bounds.height)).addClip()
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 7, yRadius: 7).fill()
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let tab = keyboardTab, order.contains(tab), isKeyboardTab(tab) else { super.keyDown(with: event); return }
        if event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76 {
            model.select(tab)
            window?.makeFirstResponder(self)
            return
        }
        let visible = order.filter(isKeyboardTab)
        guard let index = visible.firstIndex(of: tab) else { return }
        let next: Int
        switch event.keyCode {
        case 123: next = max(0, index - 1)
        case 124: next = min(visible.count - 1, index + 1)
        case 115: next = 0
        case 119: next = visible.count - 1
        default: super.keyDown(with: event); return
        }
        keyboardTab = visible[next]
        scrollIntoView(visible[next])
        noteFocusRingMaskChanged()
        let target = visible[next]
        if let rect = frame(of: target) {
            NSAccessibility.post(element: accessibilityTab(target, rect: screenRect(rect)), notification: .focusedUIElementChanged)
        }
    }

    private func accessibilityTab(_ tab: Tab, rect: NSRect) -> BraveTabAccessibility {
        let element = tabElements.element(for: tab.id) {
            BraveTabAccessibility(tab: tab, frame: rect, parent: self,
                                  onPress: { [weak self] in self?.model.select(tab) },
                                  onClose: { [weak self] in self?.closeWithMouse(tab) })
        }
        element.update(frame: rect)
        return element
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = palette.frame.cgColor
        newTabButton.palette = palette
        if colorsDirty { applyColors() }
    }

    override func viewDidChangeEffectiveAppearance() {
        colorsDirty = true
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        let scale = window?.backingScaleFactor ?? 2
        for layer in layers.values { layer.setScale(scale) }
        for header in headers.values { header.setScale(scale) }
    }

    private var isDark: Bool { palette.isPrivate || isDarkAppearance }

    private func applyColors() {
        colorsDirty = false
        let colors = BraveTabColors(view: self, palette: palette)
        self.colors = colors
        withoutAnimation {
            for layer in layers.values { layer.applyColors(colors) }
            for band in splitBands.values { band.backgroundColor = colors.hover }
            updateGroupColors()
        }
    }

    private func updateGroupColors() {
        let dark = isDark
        let frame = cg(palette.groupGround), glass = palette.glass != nil
        for (id, header) in headers {
            guard let group = model.group(id: id) else { continue }
            header.isDropTarget = dragging?.tab.groupID == id
            header.update(group: group, count: model.tabs(in: group).count, dark: dark, background: frame, onGlass: glass)
            underlines[id]?.backgroundColor = group.color.cgColor(dark: dark, alpha: glass ? 0.8 : TabGroupColor.underlineAlpha, over: frame)
        }
    }

    // MARK: Model

    /// Rebuilds the tab list after a structure change, animating the difference.
    func reload(animated: Bool) {
        let tabs = model.stripTabs
        let ids = Set(tabs.map(\.id))
        let scale = window?.backingScaleFactor ?? 2
        let animate = animated && window != nil
        var inserted: [CALayer] = []
        for tab in tabs where layers[tab.id] == nil {
            let layer = BraveTabLayer(tab: tab)
            layer.setScale(scale)
            if let colors { layer.applyColors(colors) }
            layers[tab.id] = layer
            tabsLayer.addSublayer(layer)
            inserted.append(layer)
        }
        for (id, layer) in layers where !ids.contains(id) {
            layers[id] = nil
            if hovered === layer { Preconnect.endTabHover(layer.tab); hovered = nil; hideHoverCard() }
            if animate {
                layer.isClosing = true
                closing.append(layer)
            } else {
                layer.removeFromSuperlayer()
            }
        }
        // Group headers and underlines.
        let groups = model.liveGroups
        let groupIDs = Set(groups.map(\.id))
        for group in groups where headers[group.id] == nil {
            let header = BraveGroupHeaderLayer(groupID: group.id, style: style)
            header.setScale(scale)
            headers[group.id] = header
            tabsLayer.addSublayer(header)
            let line = CALayer()
            line.cornerRadius = 1
            underlines[group.id] = line
            tabsLayer.addSublayer(line)
            inserted.append(header)
        }
        for (id, header) in headers where !groupIDs.contains(id) {
            headers[id] = nil
            if hoveredHeader === header { hoveredHeader = nil }
            let line = underlines.removeValue(forKey: id)
            if animate {
                closing.append(header)
                if let line { closing.append(line) }
            } else {
                header.removeFromSuperlayer()
                line?.removeFromSuperlayer()
            }
        }
        order = tabs
        withoutAnimation { updateGroupColors() }
        // Cheap: unchanged titles and favicons (by identity) are skipped.
        for layer in layers.values { layer.update(field: .url) }
        updateStates()
        if animate {
            // New tabs and headers grow from zero width at their slot (Chromium).
            let frames = computeFrames()
            withoutAnimation {
                for layer in inserted {
                    let id = (layer as? BraveTabLayer)?.tab.id ?? (layer as? BraveGroupHeaderLayer)?.groupID
                    guard let id, let frame = frames.tabs[id] ?? frames.headers[id] else { continue }
                    layer.frame = CGRect(x: frame.minX, y: 0, width: 0, height: Self.height)
                    (layer as? BraveTabLayer)?.layoutParts()
                    (layer as? BraveGroupHeaderLayer)?.layoutParts()
                }
                for id in groupIDs where underlines[id]?.frame == .zero {
                    if let frame = frames.underlines[id] { underlines[id]?.frame = CGRect(x: frame.minX, y: frame.minY, width: 0, height: frame.height) }
                }
            }
        }
        layoutTabs(animated: animate)
    }

    func update(_ tab: Tab, field: Tab.Field) {
        guard let layer = layers[tab.id] else { return }
        withoutAnimation {
            layer.update(field: field)
            if field == .title || field == .audio || field == .loading { layer.layoutParts() }
        }
    }

    func selectionChanged() {
        updateStates()
        withoutAnimation { for layer in layers.values { layer.layoutParts() } }
        // Selected tab may need a different width (active min width) or scrolling into view.
        layoutTabs(animated: false)
        if keyboardTab != nil { resetKeyboardTab() }
        if let selected = model.selectedTab { scrollIntoView(selected) }
    }

    /// Applies active/hover state; `fading` layers animate their color change
    /// (Chromium's hover fade), everything else switches instantly.
    private func updateStates(fading: [BraveTabLayer] = []) {
        let selected = model.selectedTab
        let list = isDragging ? dragOrder : order
        for tab in list {
            guard let layer = layers[tab.id] else { continue }
            layer.isActive = tab === selected
            layer.isHovered = layer === hovered
        }
        let visible = list.indices.filter { !isCollapsed(list[$0]) }
        withoutAnimation {
            for (index, position) in visible.enumerated() {
                let tab = list[position]
                guard let layer = layers[tab.id] else { continue }
                // Separator hidden next to the active or hovered tab, and before a group header; shown after the last tab.
                let next = index + 1 < visible.count ? list[visible[index + 1]] : nil
                let nextLayer = next.flatMap { layers[$0.id] }
                let nextHidden = nextLayer.map { $0.isActive || $0 === hovered || $0.isPinned } ?? false
                // Brave hides the separator before a group chip (a collapsed group's too:
                // its first tab isn't in `visible`, so look at the full order).
                let following = position + 1 < list.count ? list[position + 1] : nil
                let headerFollows = following.map { startsGroup($0, after: tab) } ?? false
                layer.showsSeparator = !(layer.isActive || layer === hovered || nextHidden || layer === dragging || headerFollows)
                if let colors, !fading.contains(layer) { layer.applyColors(colors) }
            }
        }
        if let colors, !fading.isEmpty {
            animateLayers(0.15) { for layer in fading { layer.applyColors(colors) } }
        }
    }

    private func isCollapsed(_ tab: Tab) -> Bool {
        guard let group = model.group(for: tab) else { return false }
        return group.isCollapsed && layers[tab.id] !== dragging
    }

    private var isDragging: Bool { dragging != nil || draggingGroup != nil }

    private func isGroupDragMember(_ tab: Tab) -> Bool { draggingGroup != nil && tab.groupID == draggingGroup }

    /// True when `tab` is the first tab of a group (a header precedes it).
    private func startsGroup(_ tab: Tab, after previous: Tab?) -> Bool {
        guard let id = model.group(for: tab)?.id else { return false }
        return previous.flatMap { model.group(for: $0)?.id } != id
    }

    // MARK: Layout

    private var tabsStart: CGFloat { leadingInset }
    // Leave room for the new-tab button and a draggable area.
    private var tabsEnd: CGFloat { bounds.width - 78 }

    private struct Frames {
        var tabs: [UUID: CGRect] = [:]
        var headers: [UUID: CGRect] = [:]
        var underlines: [UUID: CGRect] = [:]
    }

    /// Tab, header and underline frames in `tabsLayer` coordinates for the current (or dragged) order.
    private func computeFrames() -> Frames {
        let list = isDragging ? dragOrder : order
        let pinned = list.filter { $0.kind != .normal }
        let normal = list.filter { $0.kind == .normal }
        let visibleNormal = normal.filter { !isCollapsed($0) }
        var headerWidths: [UUID: CGFloat] = [:]
        var previous: Tab?
        for tab in normal {
            if startsGroup(tab, after: previous), let id = model.group(for: tab)?.id {
                headerWidths[id] = headers[id]?.preferredWidth ?? 38
            }
            previous = tab
        }
        // Headers sit in the row like tabs (overlapping their neighbors by `overlap`).
        let headerTotal = headerWidths.values.reduce(0) { $0 + $1 - overlap }
        let available = tabsEnd - tabsStart
        let pinnedSpan = pinned.isEmpty ? 0 : CGFloat(pinned.count) * (pinnedWidth - overlap) + (normal.isEmpty ? overlap : 0)
        var widths: [UUID: CGFloat] = [:]
        if !visibleNormal.isEmpty {
            let space = available - pinnedSpan - headerTotal + overlap * CGFloat(visibleNormal.count - 1)
            var width = min(standardWidth, max(minInactiveWidth, space / CGFloat(visibleNormal.count)))
            if let frozen = frozenWidth { width = min(width, frozen) }
            var activeWidth = width
            let selected = width < minActiveWidth ? model.selectedTab : nil
            if let selected, visibleNormal.count > 1, visibleNormal.contains(where: { $0 === selected }) {
                activeWidth = minActiveWidth
                width = max(minInactiveWidth, (space - minActiveWidth) / CGFloat(visibleNormal.count - 1))
            }
            // Whole points, remainder spread over the first tabs (Chromium rounds the same way).
            let base = floor(width)
            let fixed = activeWidth != width ? floor(activeWidth) + base * CGFloat(visibleNormal.count - 1) : base * CGFloat(visibleNormal.count)
            var extra = frozenWidth == nil ? Int((space - fixed).rounded(.down)) : 0
            if width >= standardWidth || width <= minInactiveWidth { extra = 0 }
            // The remainder goes 1 pt at a time to the leftmost tabs (the active one
            // too, unless it has its own minimum width), as Chromium does.
            let activeIsSpecial = activeWidth != width
            for tab in visibleNormal {
                let special = activeIsSpecial && tab === selected
                var w = special ? floor(activeWidth) : base
                if extra > 0 && !special && w < standardWidth { w += 1; extra -= 1 }
                widths[tab.id] = w
            }
        }
        var frames = Frames()
        widestTab = 0
        var x: CGFloat = 0
        previous = nil
        var groupStart: [UUID: CGFloat] = [:]
        var groupEnd: [UUID: CGFloat] = [:]
        for tab in list {
            if tab.kind == .normal, startsGroup(tab, after: previous), let id = model.group(for: tab)?.id {
                let w = headerWidths[id] ?? 38
                frames.headers[id] = CGRect(x: x, y: 0, width: w, height: Self.height)
                // Brave's underline runs from 2 pt inside the chip to 2 pt inside the last pill
                // (a collapsed group: under the chip alone).
                groupStart[id] = x + 3 + 2
                groupEnd[id] = x + w - 3 - 2
                x += w - overlap
            }
            previous = tab
            if isCollapsed(tab) {
                frames.tabs[tab.id] = CGRect(x: x, y: 0, width: 0, height: Self.height)
                continue
            }
            let w = tab.kind == .normal ? (widths[tab.id] ?? standardWidth) : pinnedWidth
            widestTab = max(widestTab, w)
            frames.tabs[tab.id] = CGRect(x: x, y: 0, width: w, height: Self.height)
            if let id = model.group(for: tab)?.id { groupEnd[id] = x + w - 3 - 2 }
            x += w - overlap
        }
        for (id, start) in groupStart {
            guard let end = groupEnd[id] else { continue }
            frames.underlines[id] = CGRect(x: start, y: Self.height - style.groupLineInset, width: max(0, end - start), height: 2)
        }
        contentWidth = list.isEmpty ? 0 : x + overlap
        return frames
    }

    override func layout() {
        super.layout()
        layoutTabs(animated: false)
    }

    func layoutTabs(animated: Bool) {
        defer {
            if let keyboardTab {
                if !order.contains(keyboardTab) || !isKeyboardTab(keyboardTab) { resetKeyboardTab() }
                else { noteFocusRingMaskChanged() }
            }
        }
        let frames = computeFrames()
        let visibleWidth = max(0, min(contentWidth, tabsEnd - tabsStart))
        scrollOffset = max(0, min(scrollOffset, contentWidth - visibleWidth))
        // The tabs in view now, or on their way through it when the strip slides, get their parts
        // (icon, title, buttons).
        let offsetBefore = animated ? tabsLayer.bounds.minX : scrollOffset
        let shownFrom = min(scrollOffset, offsetBefore) - 200
        let shownTo = max(scrollOffset, offsetBefore) + visibleWidth + 200
        func comesIntoView(_ frame: CGRect) -> Bool { frame.width > 0 && frame.maxX > shownFrom && frame.minX < shownTo }
        let body = {
            self.tabsLayer.frame = CGRect(x: self.tabsStart, y: 0, width: max(0, self.tabsEnd - self.tabsStart), height: Self.height)
            self.tabsLayer.bounds.origin.x = self.scrollOffset
            for (id, frame) in frames.tabs {
                guard let layer = self.layers[id], layer !== self.dragging, !self.isGroupDragMember(layer.tab) else { continue }
                if !layer.isFilled, comesIntoView(frame) || comesIntoView(layer.frame) { layer.fill() }
                if layer.frame != frame {
                    layer.frame = frame
                    layer.layoutParts()
                }
                let opacity: Float = frame.width == 0 ? 0 : 1
                if layer.opacity != opacity { layer.opacity = opacity }
            }
            for (id, header) in self.headers where id != self.draggingGroup {
                // A group whose last tab is being dragged out has no header slot.
                guard let frame = frames.headers[id] else { header.opacity = 0; continue }
                header.opacity = 1
                if header.frame != frame { header.frame = frame; header.layoutParts() }
            }
            for (id, line) in self.underlines where id != self.draggingGroup {
                if let frame = frames.underlines[id] {
                    line.frame = frame
                    line.opacity = 1
                } else {
                    // No slot (the group's last tab is being dragged out): the line shrinks into the header.
                    let header = frames.headers[id] ?? .zero
                    line.frame = CGRect(x: header.minX + 5, y: Self.height - self.style.groupLineInset, width: max(0, header.width - 10), height: 2)
                    line.opacity = 0
                }
            }
            self.layoutSplitBands(frames.tabs)
            for layer in self.closing {
                layer.frame.size.width = 0
                layer.opacity = 0
                (layer as? BraveTabLayer)?.layoutParts()
                (layer as? BraveGroupHeaderLayer)?.layoutParts()
            }
        }
        let doomed = closing
        closing.removeAll()
        if animated {
            animateLayers(0.2, body) { for layer in doomed { layer.removeFromSuperlayer() } }
        } else {
            withoutAnimation(body)
            for layer in doomed { layer.removeFromSuperlayer() }
        }
        placeNameField()
        // "+" follows the last tab; chevron pinned to the right.
        let plusX = tabsStart + min(contentWidth - scrollOffset, tabsEnd - tabsStart) + 4 - (contentWidth == 0 ? 4 : 0)
        let plusFrame = NSRect(x: plusX.rounded(), y: 6, width: 28, height: 28)
        if animated && newTabButton.frame != plusFrame {
            // Same 200 ms ease-out as the tabs, on the button's own layer (no view animation timer).
            let from = newTabButton.layer?.presentation()?.position
            newTabButton.frame = plusFrame
            if let layer = newTabButton.layer, let from {
                let move = CABasicAnimation(keyPath: "position")
                move.fromValue = NSValue(point: from)
                move.toValue = NSValue(point: layer.position)
                move.duration = 0.2
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(move, forKey: "slide")
            }
        } else {
            newTabButton.frame = plusFrame
        }
    }

    /// One band per split whose tabs sit next to each other in the strip: the split's tabs read as
    /// one combined tab, the focused one's own shape on top.
    private func layoutSplitBands(_ frames: [UUID: CGRect]) {
        var keep: [UUID: CALayer] = [:]
        for group in controller.splitsIfLoaded?.groups ?? [] {
            let indices = order.indices.filter { group.contains(order[$0]) }
            guard indices.count >= 2, indices.last! - indices.first! == indices.count - 1,
                  !indices.contains(where: { dragging?.tab === order[$0] }) else { continue }
            let rects = indices.compactMap { frames[order[$0].id] }.filter { $0.width > 0 }
            guard rects.count == indices.count, let first = rects.first else { continue }
            let union = rects.dropFirst().reduce(first) { $0.union($1) }
            let band = splitBands[group.id] ?? {
                let band = CALayer()
                band.cornerRadius = 10
                band.cornerCurve = .continuous
                band.backgroundColor = colors?.hover
                band.opacity = 0.75
                tabsLayer.insertSublayer(band, at: 0)
                return band
            }()
            band.frame = CGRect(x: union.minX + 1, y: 2, width: max(0, union.width - 2), height: Self.height - 4)
            keep[group.id] = band
        }
        for (id, band) in splitBands where keep[id] == nil { band.removeFromSuperlayer() }
        splitBands = keep
    }

    private func scrollIntoView(_ tab: Tab) {
        guard let layer = layers[tab.id] else { return }
        let visible = tabsEnd - tabsStart
        guard contentWidth > visible else { return }
        let frame = layer.frame
        if frame.minX < scrollOffset { scrollOffset = frame.minX }
        else if frame.maxX > scrollOffset + visible { scrollOffset = frame.maxX - visible }
        else { return }
        layoutTabs(animated: false)
    }

    override func scrollWheel(with event: NSEvent) {
        let visible = tabsEnd - tabsStart
        guard contentWidth > visible else { super.scrollWheel(with: event); return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        scrollTabs(by: delta * (event.hasPreciseScrollingDeltas ? 1 : 10), at: convert(event.locationInWindow, from: nil))
    }

    func scrollTabs(by delta: CGFloat, at point: NSPoint) {
        scrollOffset = max(0, min(contentWidth - (tabsEnd - tabsStart), scrollOffset - delta))
        layoutTabs(animated: false)
        // The tab under a stationary pointer changes as the strip scrolls.
        updateHover(point)
    }

    // MARK: Hit testing

    private func localPoint(_ point: NSPoint) -> CGPoint { CGPoint(x: point.x - tabsStart + scrollOffset, y: point.y) }

    func tabLayer(at point: NSPoint) -> BraveTabLayer? {
        guard point.x >= tabsStart, point.x < tabsStart + tabsLayer.frame.width, point.y >= 0, point.y < bounds.height else { return nil }
        let local = localPoint(point)
        // The active tab is on top where views overlap.
        func contains(_ layer: BraveTabLayer) -> Bool {
            layer.opacity > 0 && layer.frame.width > 4 && layer.frame.insetBy(dx: 2, dy: 0).contains(local)
        }
        if let id = model.selectedTab?.id, let active = layers[id], contains(active) { return active }
        for tab in order {
            if let layer = layers[tab.id], contains(layer) { return layer }
        }
        return nil
    }

    private func headerLayer(at point: NSPoint) -> BraveGroupHeaderLayer? {
        guard point.x >= tabsStart, point.x < tabsStart + tabsLayer.frame.width else { return nil }
        let local = localPoint(point)
        return headers.values.first { $0.frame.insetBy(dx: 1, dy: 4).contains(local) }
    }

    private func part(of layer: BraveTabLayer, at point: NSPoint) -> Part {
        let local = CGPoint(x: point.x - tabsStart + scrollOffset - layer.frame.minX, y: point.y - layer.frame.minY)
        if layer.closeRect.contains(local) { return .close }
        if layer.audioRect.contains(local) { return .audio }
        return .body
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        return view === hoverAnchor ? self : view
    }

    /// Where the scrolling tabs show, in this view's coordinates (PointerPredictorGeometry).
    var tabsClip: NSRect { tabsLayer.frame }

    /// Frame of a tab in this view's coordinates (for tests, menus, the hover card).
    func frame(of tab: Tab) -> NSRect? {
        guard let layer = layers[tab.id] else { return nil }
        return NSRect(x: tabsStart + layer.frame.minX - scrollOffset, y: 0, width: layer.frame.width, height: Self.height)
    }

    func frame(ofHeader id: UUID) -> NSRect? {
        guard let header = headers[id] else { return nil }
        return NSRect(x: tabsStart + header.frame.minX - scrollOffset, y: 0, width: header.frame.width, height: Self.height)
    }

    /// Strip index (into `currentSpace.tabs`) for a tab dropped at window x.
    func insertionIndex(atWindowX x: CGFloat) -> Int {
        let local = convert(NSPoint(x: x, y: 0), from: nil).x - tabsStart + scrollOffset
        let normal = model.currentSpace.tabs
        for (index, tab) in normal.enumerated() {
            guard let mid = slotMidX(tab) else { continue }
            if local < mid { return index }
        }
        return normal.count
    }

    /// Center of a tab's slot; a collapsed group's tabs share their chip's slot
    /// (so a drop lands before or after the whole collapsed group).
    private func slotMidX(_ tab: Tab, frames: Frames? = nil) -> CGFloat? {
        if let group = model.group(for: tab), group.isCollapsed, layers[tab.id] !== dragging {
            return (frames?.headers[group.id] ?? headers[group.id]?.frame).map(\.midX)
        }
        guard let frame = frames?.tabs[tab.id] ?? layers[tab.id]?.frame, frame.width > 0 else { return nil }
        return frame.midX
    }

    // MARK: Accessibility (tabs are layers, so expose them as elements)

    private var tabElements = AccessibilityCache<UUID, BraveTabAccessibility>()
    private var headerElements = AccessibilityCache<UUID, BraveLayerButtonAccessibility>()

    /// Group headers and tabs in strip order, then "+" and tab search. Elements are
    /// cached per tab / group and refreshed here.
    override func accessibilityChildren() -> [Any]? {
        var children: [Any] = []
        var previous: Tab?
        for tab in order {
            defer { previous = tab }
            if tab.kind == .normal, startsGroup(tab, after: previous), let group = model.group(for: tab),
               let header = headers[group.id], header.frame.width > 0 {
                let element = headerElements.element(for: group.id) {
                    BraveLayerButtonAccessibility(label: "", parent: self) { [weak self] in
                        guard let self, let group = self.model.group(id: group.id) else { return }
                        self.model.setCollapsed(group, !group.isCollapsed)
                    }
                }
                let id = group.id
                GroupChipAccessibility.configure(element, group: group, model: model, rename: { [weak self] in
                    guard let self, let group = self.model.group(id: id) else { return }
                    self.renameGroup(group)
                }, menu: { [weak self] in
                    guard let self, let group = self.model.group(id: id), let chip = self.frame(ofHeader: id) else { return }
                    TabGroupMenu.make(for: group, in: self.controller).popUp(positioning: nil, at: NSPoint(x: chip.minX, y: chip.maxY), in: self)
                })
                element.setAccessibilityFrame(screenRect(NSRect(x: tabsStart + header.frame.minX - scrollOffset, y: 4,
                                                                width: header.frame.width, height: 32)))
                children.append(element)
            }
            guard let layer = layers[tab.id], layer.frame.width > 0 else { continue }
            let rect = screenRect(NSRect(x: tabsStart + layer.frame.minX - scrollOffset + 3, y: 4, width: layer.frame.width - 6, height: 32))
            let element = accessibilityTab(tab, rect: rect)
            children.append(element)
        }
        tabElements.keep(Set(order.map(\.id)))
        headerElements.keep(Set(headers.keys))
        children.append(newTabButton)
        return children
    }

    private func screenRect(_ rect: NSRect) -> NSRect { window?.convertToScreen(convert(rect, to: nil)) ?? rect }

    // MARK: Mouse

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let hovered { Preconnect.endTabHover(hovered.tab) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { updateHover(convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { updateHover(convert(event.locationInWindow, from: nil)) }

    override func mouseExited(with event: NSEvent) {
        updateHover(nil)
        if frozenWidth != nil {
            frozenWidth = nil
            layoutTabs(animated: true)
        }
    }

    private func updateHover(_ point: NSPoint?) {
        guard !isDragging else { return }
        let layer = point.flatMap { tabLayer(at: $0) }
        let header = layer == nil ? point.flatMap { headerLayer(at: $0) } : nil
        if header !== hoveredHeader {
            let previous = hoveredHeader
            hoveredHeader = header
            animateLayers(0.15) {
                previous?.isHovered = false
                header?.isHovered = true
            }
        }
        let closeHover: Bool = { guard let layer, let point else { return false }; return part(of: layer, at: point) == .close }()
        if layer !== hovered {
            let previous = hovered
            previous?.closeHovered = false
            hovered = layer
            updateStates(fading: [previous, layer].compactMap { $0 })
            withoutAnimation {
                previous?.layoutParts()
                layer?.layoutParts()
            }
            scheduleHoverCard()
            Preconnect.hoverTab(layer?.tab, in: model)
        }
        if let layer = hovered, layer.closeHovered != closeHover, let colors {
            layer.closeHovered = closeHover
            animateLayers(0.1) { layer.applyColors(colors) }
        }

    }

    private func scheduleHoverCard() {
        hoverWork?.cancel()
        guard let layer = hovered else { hideHoverCard(); return }
        let tab = layer.tab
        let work = DispatchWorkItem { [weak self] in
            guard let self, let hovered = self.hovered, hovered.tab === tab, self.dragging == nil else { return }
            self.positionHoverAnchor(for: hovered)
            self.hoverCardVisible = true
            let delay = Self.hoverDelay(width: self.widestTab, pinned: self.pinnedWidth, standard: self.standardWidth)
            HoverCard.shared.show(tab, anchor: self.hoverAnchor, delay: delay)
        }
        hoverWork = work
        // The card owns the cancellable delay and immediate retargeting.
        DispatchQueue.main.async(execute: work)
    }

    /// Chromium uses the widest visible tab so all tabs in the same strip feel alike.
    static func hoverDelay(width: CGFloat, pinned: CGFloat, standard: CGFloat) -> TimeInterval {
        guard width > pinned else { return 0.3 }
        if width >= standard { return 1.3 }
        return 0.3 + 0.5 * log1p(width - pinned) / log1p(standard - pinned)
    }

    private func positionHoverAnchor(for layer: BraveTabLayer) {
        let frame = layer.frame
        hoverAnchor.frame = NSRect(x: tabsStart + frame.minX - scrollOffset + 3, y: 4, width: frame.width - 6, height: 32)
    }

    private func hideHoverCard() {
        hoverWork?.cancel()
        hoverWork = nil
        if hoverCardVisible {
            hoverCardVisible = false
            BravePanels.showHoverCard(for: nil, anchor: nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hideHoverCard()
        mouseDownHeader = nil
        guard let layer = tabLayer(at: point) else {
            mouseDownTab = nil
            if let header = headerLayer(at: point) { mouseDownHeader = header; mouseDownPoint = point; return }
            TitlebarDragRegion.dragWindow(with: event, in: window)   // empty strip: drag / double-click zoom
            return
        }
        mouseDownTab = layer
        mouseDownPoint = point
        mouseDownPart = part(of: layer, at: point)
        switch mouseDownPart {
        case .close:
            layer.closePressed = true
            if let colors { withoutAnimation { layer.applyColors(colors) } }
        case .audio:
            break
        default:
            if layer.tab !== model.selectedTab { model.select(layer.tab) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let header = mouseDownHeader {
            if draggingGroup == nil {
                guard abs(point.x - mouseDownPoint.x) > 4 || abs(point.y - mouseDownPoint.y) > 4,
                      let group = model.group(id: header.groupID) else { return }
                beginGroupDrag(header, at: point)
                // The group is the whole window: the window itself is dragged (Chrome).
                if model.allTabs.count == model.tabs(in: group).count { detachGroup(event: event); return }
            }
            if point.y < -Self.detachDistance || point.y > bounds.height + Self.detachDistance {
                detachGroup(event: event)
                return
            }
            continueGroupDrag(to: point)
            return
        }
        guard let layer = mouseDownTab, mouseDownPart == .body else { return }
        if dragging == nil {
            guard abs(point.x - mouseDownPoint.x) > 4 || abs(point.y - mouseDownPoint.y) > 4 else { return }
            beginDrag(layer, at: point)
            // Chrome: a window's only tab drags the whole window (and can merge into another strip).
            if model.stripTabs.count <= 1 && model.allTabs.count <= 1 {
                detach(layer, event: event)
                return
            }
        }
        if point.y < -Self.detachDistance || point.y > bounds.height + Self.detachDistance {
            detach(layer, event: event)
            return
        }
        continueDrag(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { mouseDownTab = nil; mouseDownPart = .none; mouseDownHeader = nil }
        if dragging != nil { endDrag(); return }
        if draggingGroup != nil { endGroupDrag(); return }
        if let header = mouseDownHeader {
            if headerLayer(at: point) === header, let group = model.group(id: header.groupID) {
                model.setCollapsed(group, !group.isCollapsed)
            }
            return
        }
        guard let layer = mouseDownTab else { return }
        switch mouseDownPart {
        case .close:
            layer.closePressed = false
            if let colors { withoutAnimation { layer.applyColors(colors) } }
            if tabLayer(at: point) === layer, part(of: layer, at: point) == .close { closeWithMouse(layer.tab) }
        case .audio:
            if part(of: layer, at: point) == .audio { layer.tab.setMuted(!layer.tab.isMuted) }
        default: break
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        middlePressedTab = tabLayer(at: convert(event.locationInWindow, from: nil))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        let point = convert(event.locationInWindow, from: nil)
        defer { middlePressedTab = nil }
        guard let pressed = middlePressedTab, let released = tabLayer(at: point),
              pressed === released || pressed.isClosing else { return }
        closeWithMouse(released.tab)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hideHoverCard()
        if let layer = tabLayer(at: point) {
            let menu = BravePanels.tabContextMenu(for: layer.tab, controller: controller)
            if menu.items.isEmpty { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else if let header = headerLayer(at: point), let group = model.group(id: header.groupID) {
            NSMenu.popUpContextMenu(TabGroupMenu.make(for: group, in: controller), with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    // MARK: Rename a group in its chip

    private(set) var nameField: TabGroupNameField?
    private var renamedGroup: UUID?

    func renameGroup(_ group: TabGroup) {
        nameField?.end(commit: true)
        guard frame(ofHeader: group.id) != nil else { return }
        let field = TabGroupNameField(group.title, font: BraveGroupHeaderLayer.font, ink: BraveTheme.textPrimary, ground: BraveTheme.omniboxFocused)
        field.onEnd = { [weak self, weak group] name in
            guard let self else { return }
            self.nameField = nil
            self.renamedGroup = nil
            if let name, let group { self.model.renameGroup(group, to: name) }
            self.controller.restoreWebFocus()
        }
        nameField = field
        renamedGroup = group.id
        addSubview(field)
        placeNameField()
        field.begin()
    }

    /// Over the chip, a little wider when the name is short.
    private func placeNameField() {
        guard let field = nameField, let id = renamedGroup else { return }
        guard let chip = frame(ofHeader: id) else { field.end(commit: true); return }
        field.frame = NSRect(x: chip.minX + 3, y: (Self.height - 24) / 2, width: max(140, chip.width - 6), height: 24)
    }

    private func closeWithMouse(_ tab: Tab) {
        // Keep the current widths so the next close button lands under the mouse.
        if tab.kind == .normal, let width = layers[tab.id]?.frame.width, width < standardWidth {
            frozenWidth = width
        }
        guard model.contains(tab) else { return }
        controller.model.close(tab)
        controller.closeIfOutOfTabs()
    }

    // MARK: Drag to reorder

    private func beginDrag(_ layer: BraveTabLayer, at point: NSPoint) {
        layer.fill()
        dragging = layer
        dragOrder = order
        dragOffset = point.x - (tabsStart + layer.frame.minX - scrollOffset)
        dragStartGroup = layer.tab.groupID
        layer.zPosition = 10
        updateStates()
    }

    /// The dragged tab's group when the drag began (restored if the drop is void).
    private var dragStartGroup: UUID?

    private func continueDrag(to point: NSPoint) {
        guard let layer = dragging else { return }
        let maxX = tabsStart + min(contentWidth, tabsEnd - tabsStart) - layer.frame.width
        let x = min(max(point.x - dragOffset, tabsStart), max(tabsStart, maxX))
        withoutAnimation { layer.frame.origin.x = x - tabsStart + scrollOffset }
        // The other tabs make way once the dragged tab's center is past the middle half of theirs;
        // over that middle, a drop opens both side by side.
        let center = point.x - dragOffset - tabsStart + scrollOffset + layer.frame.width / 2
        var others = dragOrder.filter { $0 !== layer.tab }
        let frames = computeFrames()
        let slot = dragOrder.firstIndex { $0 === layer.tab } ?? 0
        var over: Tab?
        let index = others.enumerated().first { position, tab in
            guard let mid = slotMidX(tab, frames: frames) else { return false }
            let reach = (frames.tabs[tab.id]?.width ?? 0) / 4
            if reach > 0, abs(mid - center) <= reach { over = tab }
            return (position < slot ? mid - reach : mid + reach) > center
        }?.offset ?? others.count
        setSplitTarget(over.flatMap { controller.splits.canShow(layer.tab, with: $0) ? $0 : nil }, frames: frames)
        if splitTarget != nil { return }
        others.insert(layer.tab, at: index)
        // Group membership follows the tab's position at a group's edge.
        let tab = layer.tab
        var group: UUID?
        if tab.kind == .normal || Self.dropTarget(for: tab, at: index, in: others).0 == .tabs {
            let left = index > 0 ? others[index - 1] : nil
            let leftEdge: CGFloat? = left.flatMap { frames.tabs[$0.id] }.map { $0.width > 0 ? $0.maxX - overlap : $0.maxX }
                ?? left.flatMap { model.group(for: $0) }.flatMap { frames.headers[$0.id]?.maxX }
            group = Self.dragGroup(for: tab, at: index, in: others, draggedMinX: point.x - dragOffset - tabsStart + scrollOffset,
                                   leftEdge: leftEdge, buffer: layer.frame.width / 4, model: model)
        }
        let groupChanged = tab.groupID != group
        if groupChanged {
            tab.groupID = group
            if group != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        }
        if others.map(\.id) != dragOrder.map(\.id) || groupChanged {
            dragOrder = others
            // Crossing the pinned boundary pins/unpins (applied on drop).
            updateStates()
            if groupChanged { withoutAnimation { updateGroupColors() } }
            layoutTabs(animated: true)
        }
    }

    /// The tab the dragged one would open beside, ringed above the dragged tab that covers it.
    private(set) var splitTarget: Tab?
    private let splitRing: CALayer = {
        let ring = CALayer()
        ring.cornerRadius = 8
        ring.cornerCurve = .continuous
        ring.borderWidth = 2
        ring.zPosition = 11
        return ring
    }()

    private func setSplitTarget(_ tab: Tab?, frames: Frames? = nil) {
        guard tab !== splitTarget else { return }
        splitTarget = tab
        guard let tab, let frame = (frames ?? computeFrames()).tabs[tab.id] else { splitRing.removeFromSuperlayer(); return }
        withoutAnimation {
            splitRing.frame = frame.insetBy(dx: 3, dy: 4)
            splitRing.borderColor = NSColor.controlAccentColor.cgColor
            splitRing.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            tabsLayer.addSublayer(splitRing)
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// The dragged tab was let go over the middle of another: both open side by side.
    private func dropOntoTab(_ layer: BraveTabLayer, _ other: Tab) {
        setSplitTarget(nil)
        dragging = nil
        dragOrder = []
        headers.values.forEach { $0.isDropTarget = false }
        layer.zPosition = 0
        layer.tab.groupID = dragStartGroup
        dragStartGroup = nil
        controller.splits.show(layer.tab, with: other)
        updateStates()
        layoutTabs(animated: true)
    }

    private func endDrag() {
        guard let layer = dragging else { return }
        if let other = splitTarget, model.contains(other), model.contains(layer.tab) { dropOntoTab(layer, other); return }
        setSplitTarget(nil)
        let finalOrder = dragOrder
        dragging = nil
        headers.values.forEach { $0.isDropTarget = false }
        layer.zPosition = 0
        commitDrop(of: layer.tab, order: finalOrder)
    }

    /// Applies a finished reorder drag. A tab that closed (or left the window)
    /// during the drag is left alone: moving it would bring it back.
    func commitDrop(of tab: Tab, order dragged: [Tab]) {
        let strip = model.stripTabs
        let finalOrder = dragged.filter { strip.contains($0) }   // others may have closed too
        guard strip.contains(tab), let index = finalOrder.firstIndex(of: tab) else {
            dragOrder = []
            layoutTabs(animated: true)
            return
        }
        let (section, sectionIndex) = Self.dropTarget(for: tab, at: index, in: finalOrder)
        // The membership the drag settled on (live), if that group still exists.
        let settled = tab.groupID.flatMap { model.group(id: $0) }
        let newGroup = section == .tabs ? settled : nil
        let currentIndex: Int = {
            switch model.section(of: tab) {
            case .favorites: return model.favorites.firstIndex(of: tab) ?? -1
            case .pinned: return model.currentSpace.pinned.firstIndex(of: tab) ?? -1
            case .tabs: return model.currentSpace.tabs.firstIndex(of: tab) ?? -1
            }
        }()
        let groupChanged = dragStartGroup != newGroup?.id
        tab.groupID = newGroup?.id
        dragStartGroup = nil
        if section == model.section(of: tab) && sectionIndex == currentIndex {
            if groupChanged { model.groupsDidChange("Move Tab") } else { updateStates(); layoutTabs(animated: true) }
        } else {
            model.move(tab, to: section, index: sectionIndex)   // → .structure → reload(animated:)
        }
        // A split's tab: the other panes come along, so the split stays together in the strip.
        controller.splitsIfLoaded?.keepTogether(tab)
    }

    /// Where a tab dropped at `index` of `list` belongs: among pinned tabs it
    /// becomes pinned, among normal tabs it becomes normal; at the boundary it keeps its kind.
    static func dropTarget(for tab: Tab, at index: Int, in list: [Tab]) -> (BrowserModel.Section, Int) {
        let others = list.filter { $0 !== tab }
        let pinnedCount = others.filter { $0.kind != .normal }.count
        let favoriteCount = others.filter { $0.kind == .favorite }.count
        let pinned = index < pinnedCount || (index == pinnedCount && tab.kind != .normal)
        guard pinned else { return (.tabs, max(0, index - pinnedCount)) }
        if tab.kind == .favorite && index <= favoriteCount { return (.favorites, index) }
        return (.pinned, max(0, index - favoriteCount))
    }

    /// Group a tab dropped at `index` of `list` joins (no geometry: vertical
    /// strip and tests): between two members of an expanded group → that group;
    /// at a group's edge it keeps its own membership; otherwise none.
    static func dropGroup(for tab: Tab, at index: Int, in list: [Tab], model: BrowserModel) -> TabGroup? {
        let left = index > 0 ? model.group(for: list[index - 1]) : nil
        let right = index + 1 < list.count ? model.group(for: list[index + 1]) : nil
        if let left, left === right, !left.isCollapsed { return left }
        if let own = model.group(id: tab.groupID ?? UUID()), own === left || own === right { return own }
        return nil
    }

    /// Chromium's `TabDragController::GetTabGroupForTargetIndex`: between two
    /// tabs of one group the tab is in that group; at the boundary between
    /// different groups (or a group and no group) its leading edge decides:
    /// left of the left neighbor's trailing edge → the left group, else the
    /// right one. A quarter tab width of stickiness keeps its current group, so
    /// it doesn't flicker at the edge. Collapsed groups are never joined.
    static func dragGroup(for tab: Tab, at index: Int, in list: [Tab], draggedMinX: CGFloat, leftEdge: CGFloat?,
                          buffer: CGFloat, model: BrowserModel) -> UUID? {
        func expandedGroup(_ i: Int) -> UUID? {
            guard list.indices.contains(i), list[i].kind == .normal, let group = model.group(for: list[i]),
                  !group.isCollapsed else { return nil }
            return group.id
        }
        let left = expandedGroup(index - 1), right = expandedGroup(index + 1)
        if left == right { return left }
        let current = tab.groupID
        var edge = leftEdge ?? 0
        // The trailing quarter of a tab beyond the group still snaps to its end.
        // Leave extra room to move back out without flickering at that boundary.
        if left != nil && right == nil { edge += min(32, buffer) }
        if left != nil && left == current { edge += buffer }
        if right != nil && right == current && edge > buffer { edge -= buffer }
        return draggedMinX < edge ? left : right
    }

    // MARK: Drag a group chip (moves the whole group)

    private func beginGroupDrag(_ header: BraveGroupHeaderLayer, at point: NSPoint) {
        guard let group = model.group(id: header.groupID) else { return }
        hideHoverCard()
        draggingGroup = group.id
        dragOrder = order
        groupDragOffset = point.x - (tabsStart + header.frame.minX - scrollOffset)
        groupDragIndex = model.currentSpace.tabs.filter { $0.groupID != group.id }.count
        if let first = model.tabs(in: group).first, let start = model.currentSpace.tabs.firstIndex(of: first) {
            groupDragIndex = start
        }
        header.zPosition = 10
        underlines[group.id]?.zPosition = 10
        for tab in model.tabs(in: group) {
            layers[tab.id]?.fill()
            layers[tab.id]?.zPosition = 10
        }
        updateStates()
    }

    private func continueGroupDrag(to point: NSPoint) {
        guard let id = draggingGroup, let group = model.group(id: id), let header = headers[id] else { return }
        let members = model.tabs(in: group)
        let memberFrames = members.compactMap { layers[$0.id]?.frame }
        let blockStart = header.frame.minX
        let blockEnd = max(header.frame.maxX, memberFrames.map(\.maxX).max() ?? 0)
        let blockWidth = blockEnd - blockStart
        let maxX = tabsStart + min(contentWidth, tabsEnd - tabsStart) - blockWidth
        let x = min(max(point.x - groupDragOffset, tabsStart), max(tabsStart, maxX)) - tabsStart + scrollOffset
        let dx = x - blockStart
        withoutAnimation {
            header.frame.origin.x += dx
            underlines[id]?.frame.origin.x += dx
            for tab in members { layers[tab.id]?.frame.origin.x += dx }
        }
        // Target: before the first other normal tab (or other group's chip) whose
        // center is right of the block's center, never inside another group.
        let center = x + blockWidth / 2
        let frames = computeFrames()
        let others = model.currentSpace.tabs.filter { $0.groupID != id }
        var index = others.firstIndex { tab in
            let frame: CGRect? = model.group(for: tab).flatMap { other in
                other.isCollapsed || tab === model.tabs(in: other).first ? frames.headers[other.id] : nil
            } ?? frames.tabs[tab.id]
            guard let frame, frame.width > 0 || model.group(for: tab)?.isCollapsed == true else { return false }
            return frame.midX > center
        } ?? others.count
        while index > 0, index < others.count, let gid = others[index].groupID, others[index - 1].groupID == gid { index += 1 }
        if index != groupDragIndex || dragOrder.isEmpty {
            groupDragIndex = index
            var normal = others
            normal.insert(contentsOf: members, at: min(index, normal.count))
            dragOrder = model.favorites + model.currentSpace.pinned + normal
            layoutTabs(animated: true)
        }
    }

    private func endGroupDrag() {
        guard let id = draggingGroup else { return }
        draggingGroup = nil
        headers[id]?.zPosition = 0
        underlines[id]?.zPosition = 0
        dragOrder = []
        if let group = model.group(id: id) {
            for tab in model.tabs(in: group) { layers[tab.id]?.zPosition = 0 }
            let before = model.currentSpace.tabs.map(\.id)
            model.moveGroup(group, toIndex: groupDragIndex)
            if model.currentSpace.tabs.map(\.id) == before { updateStates(); layoutTabs(animated: true) }
        } else {
            layoutTabs(animated: true)
        }
    }

    /// The chip left the strip vertically: the group tears off into a new window
    /// (or, when it is the whole window, the window itself is dragged).
    private func detachGroup(event: NSEvent) {
        guard let id = draggingGroup, model.group(id: id) != nil else { return }
        let offset = groupDragOffset
        releaseGroupDrag(id)
        mouseDownHeader = nil
        layoutTabs(animated: true)
        TabDragSession.tearOff(.group(id), from: self, grab: offset, at: TabDragSession.screenPoint(event))
    }

    /// Lets go of a group drag without moving the group (it leaves the strip).
    private func releaseGroupDrag(_ id: UUID) {
        draggingGroup = nil
        headers[id]?.zPosition = 0
        underlines[id]?.zPosition = 0
        if let group = model.group(id: id) { for tab in model.tabs(in: group) { layers[tab.id]?.zPosition = 0 } }
        dragOrder = []
    }

    // MARK: Tear off into a new window / attach to another strip

    /// The dragged tab left the strip (or is the window's only tab): it tears
    /// off into a window that follows the mouse (`TabDragSession`, which also
    /// attaches it to any strip the mouse enters) until the mouse is released.
    private func detach(_ layer: BraveTabLayer, event: NSEvent) {
        let grab = releaseTabDrag(layer)
        mouseDownTab = nil
        mouseDownPart = .none
        hideHoverCard()
        TabDragSession.tearOff(.tab(layer.tab), from: self, grab: grab, at: TabDragSession.screenPoint(event))
    }

    /// Lets go of a tab drag without committing it; returns the grab offset.
    @discardableResult
    private func releaseTabDrag(_ layer: BraveTabLayer) -> CGFloat {
        let grab = dragOffset
        setSplitTarget(nil)
        dragging = nil
        dragOrder = []
        // A drag that leaves the strip drops the live group membership it picked up.
        if model.stripTabs.contains(layer.tab) { layer.tab.groupID = dragStartGroup }
        dragStartGroup = nil
        layer.zPosition = 0
        withoutAnimation { updateGroupColors() }
        if model.stripTabs.contains(layer.tab) { layoutTabs(animated: true) }
        return grab
    }

    // MARK: Drop links onto the strip (opens a new tab)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = URLDrop.url(from: sender) else { return false }   // web pages only from a page's drag
        let point = convert(sender.draggingLocation, from: nil)
        if let layer = tabLayer(at: point) { layer.tab.load(url); model.select(layer.tab) } else { controller.open(url, newTab: true) }
        return true
    }
}

// MARK: - Cross-window drags (TabDragSession)

extension BraveTabStrip: TabDragHost {
    var dragHostController: BrowserWindowController { controller }

    private func localPoint(fromScreen point: NSPoint) -> NSPoint? {
        guard let window else { return nil }
        return convert(window.convertPoint(fromScreen: point), from: nil)
    }

    func dragAttachIndex(atScreenPoint point: NSPoint) -> Int? {
        guard !isHiddenOrHasHiddenAncestor, let local = localPoint(fromScreen: point), let window else { return nil }
        // Chromium attaches over the strip, with a little vertical magnetism.
        guard local.x >= tabsStart - 20, local.x <= bounds.width, local.y >= -15, local.y <= bounds.height + 15 else { return nil }
        return insertionIndex(atWindowX: window.convertPoint(fromScreen: point).x)
    }

    func adoptDrag(of tab: Tab, at point: NSPoint, grab: CGFloat) {
        guard let layer = layers[tab.id], let local = localPoint(fromScreen: point) else { return }
        hideHoverCard()
        mouseDownTab = layer
        mouseDownPart = .body
        mouseDownPoint = local
        beginDrag(layer, at: local)
        dragOffset = min(max(grab, 6), max(6, layer.frame.width - 6))
        continueDrag(to: local)
    }

    func adoptDrag(ofGroup id: UUID, at point: NSPoint, grab: CGFloat) -> Bool {
        guard let header = headers[id], let local = localPoint(fromScreen: point) else { return false }
        hideHoverCard()
        mouseDownHeader = header
        mouseDownPoint = local
        beginGroupDrag(header, at: local)
        groupDragOffset = min(max(grab, 4), max(4, header.frame.width - 4))
        continueGroupDrag(to: local)
        return true
    }

    func adoptedDragMoved(to point: NSPoint) -> Bool {
        guard let local = localPoint(fromScreen: point) else { return false }
        let outside = local.y < -Self.detachDistance || local.y > bounds.height + Self.detachDistance
        if let id = draggingGroup {
            if outside { releaseGroupDrag(id); mouseDownHeader = nil; layoutTabs(animated: true); return false }
            continueGroupDrag(to: local)
            return true
        }
        guard let layer = dragging else { return false }
        if outside { releaseTabDrag(layer); mouseDownTab = nil; return false }
        continueDrag(to: local)
        return true
    }

    func adoptedDragEnded(at point: NSPoint) {
        if draggingGroup != nil { endGroupDrag() } else if dragging != nil { endDrag() }
        mouseDownTab = nil
        mouseDownHeader = nil
        mouseDownPart = .none
    }

    func tearOffGrab(windowSize: NSSize, grab: CGFloat) -> NSPoint {
        NSPoint(x: leadingInset + grab, y: windowSize.height - 20)
    }

    func dragSessionDidEnd() {
        if let id = draggingGroup { releaseGroupDrag(id) }
        if let layer = dragging { releaseTabDrag(layer) }
        mouseDownTab = nil
        mouseDownHeader = nil
        mouseDownPart = .none
    }
}

extension BraveChrome {
    /// BrowserChrome: the strip's active tab moves before a not-yet-loaded page is made.
    func showSelectionEarly() { strip.selectionChanged() }
}
