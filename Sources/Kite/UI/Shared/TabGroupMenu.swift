import AppKit

/// A chrome that shows group headers: the sidebar's cards (Vertical), the strip's chips (Horizontal).
@MainActor
protocol TabGroupChrome: AnyObject {
    /// Edits the name in place, in the header itself.
    func renameGroup(_ group: TabGroup)
    func newTab(in group: TabGroup)
}

/// The one menu of a tab group, in both layouts (Ardia's order): the header's right-click and its
/// accessibility "Group Options". Pinning, moving to a space and the card's look exist in Vertical only.
@MainActor
enum TabGroupMenu {
    static func make(for group: TabGroup, in controller: BrowserWindowController) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let model = controller.model, sidebar = controller.chrome as? ArcChrome
        guard exists(group, in: controller) else { return menu }
        // The group may be gone (or in another window) by the time an item is chosen.
        func item(_ title: String, enabled: Bool = true, _ action: @escaping (BrowserWindowController) -> Void) -> ArcMenuItem {
            let item = ArcMenuItem(title) { [weak controller] in
                guard let controller, exists(group, in: controller) else { return }
                action(controller)
            }
            item.isEnabled = enabled
            return item
        }
        let members = model.tabs(in: group), isUsers = group.agentClient == nil

        var first: [NSMenuItem] = [item("New Tab in Group") { ($0.chrome as? TabGroupChrome)?.newTab(in: group) },
                                   item("Rename…") { ($0.chrome as? TabGroupChrome)?.renameGroup(group) }]
        first += ArcChrome.copyItems(members, titles: ("Copy All Links", "Copy All Links as Markdown"), hint: false) { [weak controller] _, markdown in
            guard let controller, exists(group, in: controller) else { return }
            let count = ArcChrome.copyLinks(controller.model.tabs(in: group), markdown: markdown)
            (controller.chrome as? ArcChrome)?.showCopied(count)
        }
        first.append(item("Duplicate Group", enabled: isUsers) { $0.model.duplicateGroup(group) })

        var placing: [NSMenuItem] = []
        if let sidebar {
            // Ardia pins a group into its pinned section; Kite's pinned section holds folders.
            placing.append(item("Pin Group", enabled: isUsers) { ($0.chrome as? ArcChrome)?.pinGroup(group) })
            placing.append(moveToItem(for: group, in: controller, item))
            placing.append(sidebar.groupCustomizeItem(for: group))
        } else {
            placing.append(windowItem(title: "Move to Window", for: group, in: controller, item))
        }
        placing.append(sortItem(members, item: item, group: group))

        let last = [item("Sleep Tabs", enabled: members.contains(where: \.isLive)) { controller in
                        for tab in controller.model.tabs(in: group) where tab.isLive { controller.model.unload(tab) }
                    },
                    item("Ungroup", enabled: isUsers) { $0.model.ungroup(group) },
                    item("Close Group") { TabGroupActions.closeGroup(group, in: $0) }]
        ArcChrome.addSections([first, [colorItem(for: group, in: controller)], placing, last], to: menu)
        return menu
    }

    private typealias Make = (_ title: String, _ enabled: Bool, _ action: @escaping (BrowserWindowController) -> Void) -> ArcMenuItem

    private static func exists(_ group: TabGroup, in controller: BrowserWindowController) -> Bool {
        controller.model.groups.contains { $0 === group }
    }

    private static func colorItem(for group: TabGroup, in controller: BrowserWindowController) -> NSMenuItem {
        let item = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        item.view = TabGroupColorRow(selected: group.surface == .color ? group.color : nil, sidebar: controller.chrome is ArcChrome) { [weak controller] color in
            guard let controller, exists(group, in: controller) else { return }
            controller.model.updateGroup(group, color: color, surface: .color)
        }
        return item
    }

    private static func moveToItem(for group: TabGroup, in controller: BrowserWindowController, _ item: Make) -> NSMenuItem {
        let sub = NSMenu(), model = controller.model
        sub.autoenablesItems = false
        if model.spaces.count > 1 {
            let spaces = NSMenu()
            for (index, other) in model.spaces.enumerated() where other !== model.currentSpace {
                let entry = item(other.name, true) {
                    $0.model.moveGroup(group, toSpaceAt: index)
                    ($0.chrome as? ArcChrome)?.sidebar.showToast("Moved to \(other.name)")
                }
                entry.image = ArcChrome.menuImage(for: other)
                spaces.addItem(entry)
            }
            sub.addItem(ArcChrome.submenu("Space", spaces))
        }
        sub.addItem(windowItem(title: "Window", for: group, in: controller, item))
        return ArcChrome.submenu("Move to", sub)
    }

    private static func windowItem(title: String, for group: TabGroup, in controller: BrowserWindowController, _ item: Make) -> NSMenuItem {
        let windows = NSMenu(), model = controller.model
        windows.autoenablesItems = false
        // Not for the only group of a window: it would just be the same window again (Chrome).
        let toNew = item("New Window", model.stripTabs.contains { $0.groupID != group.id }) { TabGroupActions.moveGroupToNewWindow(group, from: $0) }
        windows.addItem(toNew)
        let others = TabGroupActions.otherWindows(for: controller)
        if !others.isEmpty { windows.addItem(.separator()) }
        for window in others {
            windows.addItem(item(TabGroupActions.windowName(window), true) { [weak window] in
                guard let window else { return }
                TabGroupActions.moveGroup(group, from: $0, to: window, at: .max)
            })
        }
        let entry = ArcChrome.submenu(title, windows)
        entry.isEnabled = toNew.isEnabled || !others.isEmpty
        return entry
    }

    private static func sortItem(_ members: [Tab], item: Make, group: TabGroup) -> NSMenuItem {
        let sub = NSMenu()
        sub.autoenablesItems = false
        for (title, key) in [("By Site", BrowserModel.TabSortKey.site), ("By Title", .title)] {
            sub.addItem(item(title, BrowserModel.sortChanges(members, by: key)) { $0.model.sortTabs(in: group, by: key) })
        }
        let entry = ArcChrome.submenu("Sort Tabs", sub)
        entry.isEnabled = sub.items.contains { $0.isEnabled }
        return entry
    }
}

/// The nine group colors in one row of the group menu, the group's own with a check.
@MainActor
final class TabGroupColorRow: NSView {
    static let size: CGFloat = 18, gap: CGFloat = 8
    private(set) var swatches: [Swatch] = []

    init(selected: TabGroupColor?, sidebar: Bool, pick: @escaping (TabGroupColor) -> Void) {
        let colors = TabGroupColor.allCases, count = CGFloat(colors.count)
        // The menu's own text starts 14 pt in when no item has a check mark.
        let inset: CGFloat = 14
        super.init(frame: NSRect(x: 0, y: 0, width: inset * 2 + count * Self.size + (count - 1) * Self.gap, height: Self.size + 10))
        for (index, color) in colors.enumerated() {
            let swatch = Swatch(color: color, tint: sidebar ? NSColor(srgbHex: color.ardiaHex) : color.dynamicColor, isSelected: color == selected)
            swatch.frame = NSRect(x: inset + CGFloat(index) * (Self.size + Self.gap), y: 5, width: Self.size, height: Self.size)
            swatch.onPick = { [weak self] in
                self?.enclosingMenuItem?.menu?.cancelTracking()
                pick(color)
            }
            swatches.append(swatch)
            addSubview(swatch)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    final class Swatch: NSView {
        let color: TabGroupColor
        private let tint: NSColor, isSelected: Bool
        private var isHovered = false { didSet { needsDisplay = true } }
        var onPick: (() -> Void)?

        init(color: TabGroupColor, tint: NSColor, isSelected: Bool) {
            self.color = color
            self.tint = tint
            self.isSelected = isSelected
            super.init(frame: .zero)
            let title = color == .grey ? "Gray" : color.title
            toolTip = title
            setAccessibilityElement(true)
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(title)
            setAccessibilityValue(isSelected)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { isHovered = true }
        override func mouseExited(with event: NSEvent) { isHovered = false }
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
        }
        override func accessibilityPerformPress() -> Bool { onPick?(); return true }

        override func draw(_ dirtyRect: NSRect) {
            tint.setFill()
            NSBezierPath(ovalIn: isHovered || isSelected ? bounds : bounds.insetBy(dx: 1, dy: 1)).fill()
            guard isSelected, let shown = tint.usingColorSpace(.sRGB) else { return }
            let check = NSBezierPath()
            check.move(to: NSPoint(x: bounds.width * 0.29, y: bounds.height * 0.49))
            check.line(to: NSPoint(x: bounds.width * 0.44, y: bounds.height * 0.34))
            check.line(to: NSPoint(x: bounds.width * 0.72, y: bounds.height * 0.65))
            check.lineWidth = 1.8
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            // Dark on the light tints, white on the deep ones.
            let light = 0.299 * shown.redComponent + 0.587 * shown.greenComponent + 0.114 * shown.blueComponent > 0.55
            (light ? NSColor.black.withAlphaComponent(0.75) : .white).setStroke()
            check.stroke()
        }
    }
}

/// A group's name being edited in its own header, in both layouts. Return or a click elsewhere keeps
/// the name, Escape doesn't.
@MainActor
final class TabGroupNameField: NSTextField, NSTextFieldDelegate {
    /// Nil: cancelled.
    var onEnd: ((String?) -> Void)?

    /// The name stays exactly where the header shows it: centered on its line.
    private final class Cell: NSTextFieldCell {
        private func line(_ rect: NSRect) -> NSRect {
            let height = cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 100)).height
            return NSRect(x: rect.minX + 1, y: rect.minY + ((rect.height - height) / 2).rounded(.up), width: rect.width - 2, height: height)
        }
        override func drawingRect(forBounds rect: NSRect) -> NSRect { super.drawingRect(forBounds: line(rect)) }
        override func edit(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
            super.edit(withFrame: line(rect), in: view, editor: editor, delegate: delegate, event: event)
        }
        override func select(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
            super.select(withFrame: line(rect), in: view, editor: editor, delegate: delegate, start: start, length: length)
        }
    }
    override class var cellClass: AnyClass? { get { Cell.self } set {} }

    init(_ name: String, font: NSFont, ink: NSColor, ground: NSColor) {
        super.init(frame: .zero)
        stringValue = name
        self.font = font
        textColor = ink
        isEditable = true
        isSelectable = true
        isBordered = false
        focusRingType = .none
        drawsBackground = false   // the layer's, round and as tall as the field
        self.ground = ground
        placeholderString = "Name this group"
        delegate = self
        cell?.isScrollable = true
        cell?.usesSingleLineMode = true
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        setAccessibilityLabel("Group name")
    }

    required init?(coder: NSCoder) { fatalError() }

    private var ground = NSColor.clear
    private func paint() { effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = ground.cgColor } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); paint() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint() }

    func begin() {
        window?.makeFirstResponder(self)
        currentEditor()?.selectAll(nil)
    }

    func end(commit: Bool) {
        guard let onEnd else { return }
        self.onEnd = nil
        let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        delegate = nil
        removeFromSuperview()
        onEnd(commit ? name : nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) { end(commit: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)) else { return false }
        end(commit: false)
        return true
    }
}
