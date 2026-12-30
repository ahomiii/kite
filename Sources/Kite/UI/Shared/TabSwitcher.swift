import AppKit

// MARK: - Recent tabs (MRU)

extension BrowserWindowController {
    /// Most recently used tabs, newest first (only tabs that still exist).
    func recentTabs(limit: Int = 5) -> [Tab] {
        if recentTabIDs.isEmpty { seedRecentTabs() }
        var seen = Set<UUID>()
        var result: [Tab] = []
        for id in recentTabIDs where !seen.contains(id) {
            seen.insert(id)
            guard let tab = model.tab(id: id) else { continue }
            result.append(tab)
            if result.count == limit { break }
        }
        return result
    }

    /// The tab selected before the current one.
    var previousTabID: UUID? {
        let current = model.selectedTab?.id
        return recentTabs(limit: 2).first { $0.id != current }?.id
    }

    func noteSelection() {
        if recentTabIDs.isEmpty { seedRecentTabs(); return }
        guard let id = model.selectedTab?.id, recentTabIDs.first != id else { return }
        recentTabIDs.removeAll { $0 == id }
        recentTabIDs.insert(id, at: 0)
        if recentTabIDs.count > 64 { recentTabIDs.removeLast(recentTabIDs.count - 64) }
    }

    func seedRecentTabs() {
        recentTabIDs = model.allTabs.sorted { $0.lastActive > $1.lastActive }.map(\.id)
        if let id = model.selectedTab?.id {
            recentTabIDs.removeAll { $0 == id }
            recentTabIDs.insert(id, at: 0)
        }
    }

    var tabSwitcherView: TabSwitcher? { tabSwitcher }

    /// ⌃Tab (Arc) / ⌃` (every preset): opens the switcher, or moves its highlight.
    func handleSwitcherKey(backward: Bool) {
        if let tabSwitcher {
            tabSwitcher.advance(backward ? -1 : 1)
            return
        }
        let tabs = recentTabs(limit: 5)
        guard tabs.count > 1, let host = window?.contentView else { return }
        let switcher = TabSwitcher(controller: self, tabs: tabs, start: backward ? tabs.count - 1 : 1)
        // It lives while the shortcut's modifiers are held (⌃ for Kite's own keys).
        switcher.hold = Shortcuts.holdModifiers(backward ? "recentTabsBack" : "recentTabs")
        switcher.frame = host.bounds
        switcher.autoresizingMask = [.width, .height]
        host.addSubview(switcher)
        tabSwitcher = switcher
        switcher.present()
        // A tap so quick that ⌃ is already up (its release went to nobody), or a key with
        // nothing to hold: switch now.
        DispatchQueue.main.async { [weak self, weak switcher] in
            guard let self, let switcher, self.tabSwitcher === switcher, !AppDelegate.isBackground,
                  switcher.hold.isEmpty || !NSEvent.modifierFlags.isSuperset(of: switcher.hold) else { return }
            self.finishSwitcher(commit: true)
        }
    }

    func finishSwitcher(commit: Bool) {
        guard let switcher = tabSwitcher else { return }
        tabSwitcher = nil
        let tab = switcher.highlightedTab
        switcher.dismiss(animated: !isClosing)
        if commit, let tab { activate(tab) }
    }

    /// Closes a tab from a shared overlay (a split partner keeps the focus).
    func closeFromOverlay(_ tab: Tab) {
        if splitsIfLoaded?.closeKeepingPartner(tab) == true { return }
        model.close(tab)
    }

    /// The character a key event types with only Shift applied (⌃ and ⌘ would
    /// give control characters or nothing), lowercased for letters. Shortcuts
    /// match by it, so they follow the keyboard layout (QWERTZ, AZERTY…).
    static func typedKey(_ event: NSEvent) -> String {
        // A keystroke rewritten from a non-US layout already carries its US key.
        if KeyLayoutFallback.isRewritten(event) { return (event.charactersIgnoringModifiers ?? "").lowercased() }
        let shift = event.modifierFlags.intersection(.shift)
        let text = event.characters(byApplyingModifiers: shift) ?? event.charactersIgnoringModifiers ?? ""
        return text.lowercased()
    }
}

// MARK: - HUD

/// The recent-tab switcher: the five most recent tabs. It
/// lives while ⌃ is held; ⌃Tab / ⌃⇧Tab (or ⌃` / ⌃~) move the highlight,
/// releasing ⌃ switches, Esc cancels, ⌃W closes the highlighted tab.
final class TabSwitcher: FlippedLayerView {
    unowned let controller: BrowserWindowController
    private var tabs: [Tab]
    private var index: Int
    private let style: SharedStyle
    private let panel: FloatingPanel
    private var tiles: [SwitcherTile] = []
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private let tileSize = NSSize(width: 112, height: 104)
    private let spacing: CGFloat = 10
    private let padding: CGFloat = 12
    private var isDismissing = false
    /// Held while it shows; letting go of any of them switches.
    var hold: NSEvent.ModifierFlags = [.control]

    init(controller: BrowserWindowController, tabs: [Tab], start: Int) {
        self.controller = controller
        self.tabs = tabs
        index = max(0, min(start, tabs.count - 1))
        style = controller.chrome?.sharedStyle ?? .neutral
        panel = FloatingPanel(style: style)
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(panel)
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }

    var highlightedTab: Tab? { tabs.indices.contains(index) ? tabs[index] : nil }
    var tabCount: Int { tabs.count }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isDismissing else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    private func rebuild() {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = tabs.enumerated().map { offset, tab in
            let tile = SwitcherTile(tab: tab, style: style)
            tile.onClick = { [unowned self] in self.index = offset; self.controller.finishSwitcher(commit: true) }
            panel.addSubview(tile)
            return tile
        }
        updateHighlight()
        needsLayout = true
    }

    private func updateHighlight() {
        for (offset, tile) in tiles.enumerated() { tile.isHighlighted = offset == index }
    }

    func advance(_ step: Int) {
        guard !tabs.isEmpty else { return }
        index = (index + step + tabs.count) % tabs.count
        updateHighlight()
    }

    override func layout() {
        super.layout()
        guard !tiles.isEmpty else { return }
        let web = controller.webContainer
        let page = web.window === window && web.superview != nil ? convert(web.bounds, from: web) : bounds
        // At narrow widths the sidebar can leave less room than five tiles.
        // Wrap in reading order and keep the last row centered.
        let area = page.width >= 308 ? page : bounds
        let available = max(0, area.width - 2 * padding - 24)
        // Five recent tabs should use at most two lines, even in a short window.
        let columns = max((tiles.count + 1) / 2, min(tiles.count, Int((available + spacing) / (tileSize.width + spacing))))
        let lines = (tiles.count + columns - 1) / columns
        let width = min(tileSize.width, floor((available + spacing) / CGFloat(columns) - spacing))
        let panelWidth = padding * 2 + CGFloat(columns) * (width + spacing) - spacing
        let panelHeight = padding * 2 + CGFloat(lines) * (tileSize.height + spacing) - spacing
        let top = round(area.midY - panelHeight / 2 - area.height * 0.08)
        panel.frame = NSRect(x: round(area.midX - panelWidth / 2), y: max(8, min(top, bounds.height - panelHeight - 8)),
                             width: panelWidth, height: panelHeight)
        for (offset, tile) in tiles.enumerated() {
            let line = offset / columns
            let count = min(columns, tiles.count - line * columns)
            let inset = padding + CGFloat(columns - count) * (width + spacing) / 2
            tile.frame = NSRect(x: inset + CGFloat(offset % columns) * (width + spacing),
                                y: padding + CGFloat(line) * (tileSize.height + spacing),
                                width: width, height: tileSize.height)
        }
    }

    func present() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let consumed = MainActor.assumeIsolated { self.handle(event) }
            return consumed ? nil : event
        }
        // ⌃ released while the window was not key (or Kite not active) never
        // reaches the monitor: switch then, instead of leaving the HUD stuck.
        let center = NotificationCenter.default
        let finish: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, self.superview != nil, !AppDelegate.isBackground { self.controller.finishSwitcher(commit: true) }
            }
        }
        observers = [center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: finish)]
        if let window {
            observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: finish))
        }
        // A quick ⌃Tab tap switches without flashing the HUD: it appears after 80 ms.
        guard let layer = panel.layer else { return }
        layoutSubtreeIfNeeded()
        Motion.appear(panel, from: Motion.scale(0.97, of: layer), duration: Motion.Duration.medium, delay: 0.08)
    }

    /// Returns whether the event was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        // Every event re-checks ⌃ (the shortcut's modifiers): its release can be missed (window
        // not key, another app active). Without it the switch happens and the key goes on as usual.
        if hold.isEmpty || !flags.isSuperset(of: hold) {
            controller.finishSwitcher(commit: true)
            return false
        }
        if event.type == .flagsChanged { return false }
        // Tab, arrows, Esc and Return by key code (the same in every layout); letters
        // and punctuation by the character they type in the current layout.
        switch event.keyCode {
        case 48: advance(flags.contains(.shift) ? -1 : 1); return true  // Tab
        case 123: advance(-1); return true                              // ←
        case 124: advance(1); return true                               // →
        case 53: controller.finishSwitcher(commit: false); return true  // Esc
        case 36, 76: controller.finishSwitcher(commit: true); return true   // Return
        default: break
        }
        // The switcher's own keys again (⌃` forward in Horizontal, back in Vertical; ⌃⇧` back).
        let ids = Shortcuts.handlerIDs(for: event)
        if ids.contains("recentTabs") { advance(1); return true }
        if ids.contains("recentTabsBack") { advance(-1); return true }
        if BrowserWindowController.typedKey(event) == "w" { closeHighlighted() }   // ⌃W
        return true
    }

    private func closeHighlighted() {
        guard let tab = highlightedTab else { return }
        controller.closeFromOverlay(tab)
        tabs.removeAll { $0 === tab }
        if tabs.count < 2 { controller.finishSwitcher(commit: false); return }
        index = min(index, tabs.count - 1)
        rebuild()
    }

    func dismiss(animated: Bool = true) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        isDismissing = true
        guard animated, window != nil else { removeFromSuperview(); return }
        Motion.disappear(panel, duration: Motion.Duration.short) { [weak self] in self?.removeFromSuperview() }
    }
}

/// One switcher tile: a swatch (the style's `rowSelected`), the favicon on a
/// plate, the title underneath; the highlighted tile gets a ring.
final class SwitcherTile: HoverView {
    let tab: Tab
    private let style: SharedStyle
    private let swatch = CALayer()
    private let plate = CALayer()
    private let icon = SymbolLayer()
    private let ring = CALayer()
    private let title = NSTextField(labelWithString: "")
    var onClick: (() -> Void)?
    var isHighlighted = false { didSet { if isHighlighted != oldValue { needsDisplay = true } } }

    init(tab: Tab, style: SharedStyle) {
        self.tab = tab
        self.style = style
        super.init(frame: .zero)
        swatch.cornerRadius = 10
        swatch.cornerCurve = .continuous
        for sub in [swatch, plate, ring] {
            sub.actions = ["bounds": NSNull(), "position": NSNull(), "borderColor": NSNull(), "backgroundColor": NSNull()]
        }
        layer?.addSublayer(swatch)
        layer?.addSublayer(ring)
        plate.cornerRadius = 9
        plate.cornerCurve = .continuous
        swatch.addSublayer(plate)
        plate.addSublayer(icon)
        ring.cornerRadius = 12
        ring.cornerCurve = .continuous
        ring.borderWidth = 2.5
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.stringValue = tab.displayTitle
        addSubview(title)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(tab.displayTitle)
        if let image = tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url ?? tab.homeURL) {
            icon.setImage(image)
        } else {
            icon.setSymbol("globe", size: 16, scale: 2)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let swatchRect = CGRect(x: 6, y: 4, width: bounds.width - 12, height: 70)
        CATransaction.withoutAnimation {
            swatch.frame = swatchRect
            ring.frame = swatchRect.insetBy(dx: -3, dy: -3)
            plate.frame = CGRect(x: (swatchRect.width - 40) / 2, y: (swatchRect.height - 40) / 2, width: 40, height: 40)
            icon.frame = CGRect(x: 10, y: 10, width: 20, height: 20)
        }
        title.frame = NSRect(x: 2, y: swatchRect.maxY + 8, width: bounds.width - 4, height: 16)
    }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        swatch.backgroundColor = style.rowSelected.cgColor
        ring.borderColor = (isHighlighted ? style.switcherRing : .clear).cgColor
        plate.backgroundColor = style.tilePlate.cgColor
        plate.shadowOpacity = dark ? 0 : 0.12
        plate.shadowRadius = 2
        plate.shadowOffset = CGSize(width: 0, height: 1)
        icon.tint = (style.tileGlyph ?? style.textSecondary).cgColor
        title.textColor = isHighlighted ? style.textPrimary : style.textSecondary
        layer?.backgroundColor = isHovered && !isHighlighted ? style.rowSelected.cgColor : nil
        layer?.cornerRadius = 12
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
