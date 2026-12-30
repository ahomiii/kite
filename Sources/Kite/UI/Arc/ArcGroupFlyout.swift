import AppKit

/// Beside the sidebar, over a collapsed tab group (Dia): "New" (a new tab in the group), then every
/// tab of the group; clicking one shows it, and the collapsed card then shows it under its header.
/// It opens toward the page (right of a sidebar on the left, left of one on the right), top-aligned
/// with the group's header, and follows the pointer: it opens when the pointer comes to rest on a
/// collapsed group's header and closes once the pointer has left both the header and the flyout.
/// A view in the window's root (no window of its own), drawn like the ⌘T bar and address popup.
final class ArcGroupFlyout: NSView {
    unowned let chrome: ArcChrome
    /// The group it lists (nil: hidden).
    private(set) var group: TabGroup?
    private weak var header: ArcGroupHeaderView?
    private let surface = SurfaceView()
    private let scroll = NSScrollView()
    private let list = ArcFlippedView()
    /// "New", then the group's tabs.
    private(set) var rows: [ArcGroupFlyoutRow] = []
    private var pending: DispatchWorkItem?
    private var pointerInside = false

    static let width: CGFloat = 240
    static let padding: CGFloat = 5
    static let rowHeight: CGFloat = 36
    static let rowGap: CGFloat = 2
    /// Concentric with the rows inside (`rowRadius` + `padding`).
    static let radius: CGFloat = 12
    static let rowRadius: CGFloat = radius - padding
    /// From the edge of the group's header row (the sidebar's padding plus a little: Dia's 11 pt).
    static let gap: CGFloat = 10
    /// The pointer rests this long on a header before the flyout opens (passing over doesn't open it).
    static let openDelay: TimeInterval = 0.1
    /// Time to cross from the header to the flyout.
    static let closeDelay: TimeInterval = 0.25

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        surface.radius = Self.radius
        addSubview(surface)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        surface.addSubview(scroll)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var isShown: Bool { group != nil && superview != nil && !isHidden }

    // MARK: Pointer

    /// A header's hover changed: a collapsed group's header opens the flyout (at once when it
    /// already shows another group), leaving it starts the close timer.
    func headerHoverChanged(_ header: ArcGroupHeaderView) {
        if header.isHovered {
            guard header.group.isCollapsed else {
                if self.header === header { hide() }
                return
            }
            cancelPending()
            if isShown {
                if self.group !== header.group { show(for: header) }
                return
            }
            let work = DispatchWorkItem { [weak self, weak header] in
                guard let self, let header, header.isHovered else { return }
                self.show(for: header)
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.openDelay, execute: work)
        } else if self.header === header || !isShown {
            scheduleHide()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        cancelPending()
    }

    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        scheduleHide()
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    private func scheduleHide() {
        cancelPending()
        guard isShown else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pointerInside, self.header?.isHovered != true else { return }
            self.hide()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeDelay, execute: work)
    }

    // MARK: Showing

    /// Opens beside `header` now (its group must be collapsed).
    func show(for header: ArcGroupHeaderView) {
        cancelPending()
        let root = chrome.root
        guard header.window != nil, header.window === root.window, !header.isHidden, header.group.isCollapsed,
              chrome.model.groups.contains(where: { $0 === header.group }) else { hide(); return }
        let wasShown = isShown
        group = header.group
        self.header = header
        HoverCard.shared.hide()
        if superview !== root || root.subviews.last !== self {
            removeFromSuperview()
            root.addSubview(self, positioned: .above, relativeTo: nil)
        }
        isHidden = false
        rebuild()
        place()
        if !wasShown, !Motion.reduceMotion, window != nil {
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }
    }

    func hide() {
        cancelPending()
        pointerInside = false
        guard group != nil || superview != nil else { return }
        group = nil
        header = nil
        rows.forEach { $0.removeFromSuperview() }
        rows.removeAll()
        removeFromSuperview()
    }

    /// Tabs opened, closed or moved: the list follows, or the flyout closes with its group.
    func refresh() {
        guard isShown else { return }
        guard let header, let group, header.group === group, group.isCollapsed, header.window != nil, !header.isHidden,
              chrome.model.groups.contains(where: { $0 === group }), !chrome.model.tabs(in: group).isEmpty else {
            hide()
            return
        }
        rebuild()
        place()
    }

    private var groupTabs: [Tab] {
        guard let group else { return [] }
        return chrome.model.currentSpace.tabs.filter { $0.kind == .normal && $0.groupID == group.id }
    }

    private func rebuild() {
        guard let group else { return }
        let style = chrome.sharedStyle
        appearance = style.panelAppearance
        surface.fill = style.panelBackground
        surface.border = style.panelBorder
        layer?.shadowColor = style.panelShadow.cgColor
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        let name = group.title.isEmpty ? "Unnamed group" : group.title
        setAccessibilityLabel("\(name) tabs")

        let tabs = groupTabs
        var wanted: [ArcGroupFlyoutRow] = []
        let newRow = rows.first { $0.tab == nil } ?? ArcGroupFlyoutRow(tab: nil, chrome: chrome)
        newRow.onClick = { [weak self] in
            guard let self, let group = self.group else { return }
            self.hide()
            self.chrome.newTab(in: group)
        }
        wanted.append(newRow)
        for tab in tabs {
            let row = rows.first { $0.tab === tab } ?? ArcGroupFlyoutRow(tab: tab, chrome: chrome)
            row.onClick = { [weak self, weak tab] in
                guard let self, let tab else { return }
                self.hide()
                self.chrome.select(tab)
            }
            wanted.append(row)
        }
        for row in rows where !wanted.contains(where: { $0 === row }) { row.removeFromSuperview() }
        rows = wanted
        for (index, row) in rows.enumerated() {
            if row.superview !== list { list.addSubview(row) }
            row.style(style)
            row.update()
            row.frame = NSRect(x: Self.padding, y: Self.padding + CGFloat(index) * (Self.rowHeight + Self.rowGap),
                               width: Self.width - Self.padding * 2, height: Self.rowHeight)
        }
    }

    /// Beside the header, toward the page, top-aligned with it; kept inside the window.
    private func place() {
        guard let header else { return }
        let root = chrome.root
        let anchor = header.convert(header.bounds, to: root)
        let count = CGFloat(rows.count)
        let content = Self.padding * 2 + count * Self.rowHeight + max(0, count - 1) * Self.rowGap
        let margin: CGFloat = 8
        let height = min(content, max(Self.rowHeight + Self.padding * 2, root.bounds.height - margin * 2))
        let x = chrome.sidebarOnRight ? anchor.minX - Self.gap - Self.width : anchor.maxX + Self.gap
        let y = min(max(margin, anchor.minY), root.bounds.height - margin - height)
        frame = NSRect(x: x, y: y, width: Self.width, height: height)
        surface.frame = bounds
        scroll.frame = surface.bounds
        list.frame = NSRect(x: 0, y: 0, width: Self.width, height: content)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
    }

    // MARK: Self-test

    /// The anchor header (self-test).
    var anchorHeader: ArcGroupHeaderView? { header }
}

/// A flyout row: "+ New", or a tab's favicon and title. Hover lights it, a click acts,
/// right-click on a tab opens the tab's menu.
final class ArcGroupFlyoutRow: ArcHoverView {
    /// nil: the "New" row.
    let tab: Tab?
    unowned let chrome: ArcChrome
    var onClick: (() -> Void)?
    private let icon = ArcIconLayer()
    private let title = NSTextField(labelWithString: "")
    private var hoverFill: NSColor = .clear
    private var iconTint: NSColor = .secondaryLabelColor

    init(tab: Tab?, chrome: ArcChrome) {
        self.tab = tab
        self.chrome = chrome
        super.init(frame: .zero)
        layer?.addSublayer(icon)
        layer?.cornerCurve = .continuous
        icon.actions = ["contents": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        title.font = .systemFont(ofSize: 14, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        title.cell?.usesSingleLineMode = true
        addSubview(title)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    var displayedTitle: String { title.stringValue }

    /// Text and fills from the shared panel style (the ⌘T bar's).
    func style(_ style: SharedStyle) {
        hoverFill = style.rowSelected
        // "New" in the muted ink, as in the sidebar; tab titles in the bar's primary ink.
        let muted = NSColor.arcDynamic(NSColor(white: 0, alpha: 0.58), NSColor(white: 1, alpha: 0.58))
        title.textColor = tab == nil ? muted : style.textPrimary
        iconTint = muted
        needsDisplay = true
    }

    func update() {
        let scale = window?.backingScaleFactor ?? 2
        guard let tab else {
            title.stringValue = "New"
            icon.setSymbol("plus", size: 14, weight: .regular, scale: scale)
            setAccessibilityLabel("New Tab in Group")
            needsDisplay = true
            return
        }
        title.stringValue = tab.arcSidebarTitle
        setAccessibilityLabel(tab.arcSidebarTitle)
        if let image = tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url ?? tab.homeURL) {
            icon.setImage(image)
        } else {
            icon.setSymbol(tab.url == nil && tab.homeURL == nil ? "plus.square.dashed" : "globe", size: 13, weight: .regular, scale: scale)
        }
        title.alphaValue = tab.isLive || tab.id == chrome.model.selectedTab?.id ? 1 : 0.75
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        // The sidebar row's geometry: favicon at 10, title at 36.
        CATransaction.arcWithoutAnimation {
            icon.frame = CGRect(x: 10, y: (h - 16) / 2, width: 16, height: 16)
        }
        title.frame = NSRect(x: 34, y: floor((h - 18) / 2) + 0.5, width: max(0, bounds.width - 34 - 10), height: 18)
    }

    override func updateLayer() {
        layer?.cornerRadius = ArcGroupFlyout.rowRadius
        layer?.backgroundColor = isHovered || isPressed ? hoverFill.cgColor : nil
        icon.tint = iconTint.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        setPressed(true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tab, chrome.model.contains(tab) else { return nil }
        return chrome.contextMenu(for: tab)
    }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
