import AppKit

// Tab groups in the Chromium-style chrome (Brave): the colored header chip the
// tab strip draws before the group's first tab, the context-menu
// entries, and moving tabs and whole groups between windows. The groups
// themselves live in the model (Model/TabGroups.swift), shared by every preset.

extension TabGroupColor {
    /// (light, dark) sRGB of Brave's group colors (measured in Brave 1.100 on
    /// its neutral frame: chip text, underline; build/design/brave/ref/*-9colors.png).
    var braveHex: (UInt32, UInt32) {
        switch self {
        case .grey: (0x606367, 0xDADCE0)
        case .blue: (0x3871E0, 0x93B3F2)
        case .red: (0xC84031, 0xE49086)
        case .yellow: (0xEEAE3C, 0xF7D775)
        case .green: (0x3C7E40, 0x91C799)
        case .pink: (0xBF3082, 0xF091C8)
        case .purple: (0x9648EB, 0xBC8CF2)
        case .cyan: (0x357981, 0x90D7E9)
        case .orange: (0xEC9550, 0xF0B07A)
        }
    }

    /// Chromium doesn't color-match its UI: hex values reach a Display P3 screen
    /// unchanged. Tagging the saturated group colors as Display P3 gives the same
    /// pixels (sRGB tagging would desaturate them, e.g. #3871e0 → #4670d9).
    private static let uiSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    @MainActor
    func cgColor(dark: Bool, alpha: CGFloat = 1) -> CGColor {
        let hex = dark ? braveHex.1 : braveHex.0
        return CGColor(colorSpace: Self.uiSpace, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                                               CGFloat(hex & 0xFF) / 255, alpha])
            ?? NSColor(kiteHex: hex, alpha: alpha).cgColor
    }

    /// The color at `alpha` composited over `background` in sRGB, opaque (layer
    /// alpha would blend in the display's color space and drift from Brave's pixels).
    @MainActor
    func cgColor(dark: Bool, alpha: CGFloat, over background: CGColor?) -> CGColor {
        let hex = dark ? braveHex.1 : braveHex.0
        guard let background, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let bg = background.converted(to: srgb, intent: .defaultIntent, options: nil)?.components, bg.count >= 3 else {
            return cgColor(dark: dark, alpha: alpha)
        }
        let fg = [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255]
        let mixed = (0..<3).map { fg[$0] * alpha + bg[$0] * (1 - alpha) } + [1]
        return CGColor(colorSpace: Self.uiSpace, components: mixed) ?? cgColor(dark: dark, alpha: alpha)
    }

    @MainActor
    var dynamicColor: NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? braveHex.1 : braveHex.0
            return NSColor(displayP3Red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }

    static let underlineAlpha: CGFloat = 0.48
}

extension BraveChrome: TabGroupChrome {}

extension NSView {
    var isDarkAppearance: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

/// Keep the count readable even when the name truncates or the group collapses.
@MainActor
final class BraveGroupHeaderLayer: CALayer {
    let groupID: UUID
    let chromiumStyle: ChromiumStyle
    private let chip = CALayer()
    private let text = CATextLayer()
    private let countText = CATextLayer()
    private var countWidth: CGFloat = 0
    private(set) var displayedCount = 0
    private var label = ""
    private var textWidth: CGFloat = 0
    private var chipFill: CGColor?
    private var chipHoverFill: CGColor?
    private var targetFill: CGColor?
    var isHovered = false { didSet { refreshFill() } }
    var isDropTarget = false { didSet { refreshFill() } }

    private func refreshFill() {
        chip.backgroundColor = isDropTarget ? targetFill : isHovered ? chipHoverFill : chipFill
    }
    static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let maxChipWidth: CGFloat = 160
    /// Horizontal inset for the name and count.
    static let chipPadding: CGFloat = 10

    init(groupID: UUID, style: ChromiumStyle = .brave) {
        self.groupID = groupID
        chromiumStyle = style
        super.init()
        chip.cornerRadius = 8
        chip.masksToBounds = true
        addSublayer(chip)
        text.font = Self.font
        text.fontSize = 13
        text.truncationMode = .end
        text.alignmentMode = .center
        chip.addSublayer(text)
        countText.alignmentMode = .center
        chip.addSublayer(countText)
    }

    override init(layer: Any) {
        let other = layer as! BraveGroupHeaderLayer
        groupID = other.groupID
        chromiumStyle = other.chromiumStyle
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setScale(_ scale: CGFloat) { for layer in [self, text, countText, chip] { layer.contentsScale = scale } }

    private var isEmpty: Bool { label.isEmpty }
    var chipWidth: CGFloat {
        let content = countWidth + (isEmpty ? 0 : ceil(textWidth) + 7)
        return min(Self.maxChipWidth, max(chromiumStyle.unnamedChipSize, content + 2 * Self.chipPadding))
    }
    /// Horizontal slot width: the chip plus a tab's 3 pt pill inset each side.
    var preferredWidth: CGFloat { chipWidth + 6 }
    /// The chip's text (tests).
    var displayedLabel: String { label }

    /// `onGlass`: the page's colors are behind the chip, so its text takes more ink.
    func update(group: TabGroup, count: Int, dark: Bool, background: CGColor? = nil, onGlass: Bool = false) {
        label = group.title
        displayedCount = count
        let accent = NSColor(cgColor: group.color.cgColor(dark: dark)) ?? .labelColor
        let ink = accent.blended(withFraction: dark ? (onGlass ? 0.75 : 0.22) : (onGlass ? 0.82 : 0.50), of: dark ? .white : .black) ?? accent
        let name = NSAttributedString(string: label, attributes: [.font: Self.font, .foregroundColor: ink])
        let number = NSAttributedString(string: String(count), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: ink])
        text.string = name
        textWidth = name.size().width
        countText.string = number
        countWidth = ceil(number.size().width)
        chipFill = group.color.cgColor(dark: dark, alpha: 0.16, over: background)
        chipHoverFill = group.color.cgColor(dark: dark, alpha: 0.25, over: background)
        targetFill = group.color.cgColor(dark: dark, alpha: 0.34, over: background)
        refreshFill()
        layoutParts()
    }

    func layoutParts() {
        let w = bounds.width, h = bounds.height
        let cw = max(0, min(chipWidth, w - 6))
        chip.frame = CGRect(x: 3, y: 4, width: cw, height: max(0, h - 8))
        text.isHidden = isEmpty
        let x = isEmpty ? (cw - countWidth) / 2 : cw - Self.chipPadding - countWidth
        countText.frame = CGRect(x: x, y: ((chip.frame.height - 15) / 2).rounded() - 0.5,
                                 width: countWidth, height: 15)
        text.frame = CGRect(x: Self.chipPadding - 1, y: ((chip.frame.height - 17) / 2).rounded() - 0.5,
                            width: max(0, cw - 2 * Self.chipPadding - countWidth - 5), height: 17)
    }
}

/// Accessibility for a group chip: press toggles collapse (like a click),
/// "Group Options" opens the group menu (the right-click), with the tab count.
@MainActor
enum GroupChipAccessibility {
    static func configure(_ element: BraveLayerButtonAccessibility, group: TabGroup, model: BrowserModel,
                          rename: @escaping () -> Void, menu: @escaping () -> Void) {
        let name = group.title.isEmpty ? "Unnamed group" : group.title
        let count = model.tabs(in: group).count
        element.setAccessibilityLabel("Tab group \(name), \(count) tab\(count == 1 ? "" : "s"), \(group.isCollapsed ? "collapsed" : "expanded")")
        element.setAccessibilityHelp("Press to \(group.isCollapsed ? "expand" : "collapse"); Group Options for color and actions")
        if element.accessibilityCustomActions()?.isEmpty ?? true {
            element.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Rename Group") { rename(); return true },
                                                   NSAccessibilityCustomAction(name: "Group Options") { menu(); return true }])
        }
    }
}

// MARK: - Actions shared by the strips and menus

@MainActor
enum TabGroupActions {
    /// Chromium's name for a group in menus: its title, or for an unnamed group
    /// "<first tab> and N other tabs".
    static func displayName(_ group: TabGroup, in model: BrowserModel) -> String {
        if !group.title.isEmpty { return group.title }
        let tabs = model.tabs(in: group)
        guard let first = tabs.first else { return "Unnamed group" }
        let title = first.isNewTabPage ? "New Tab" : first.displayTitle
        switch tabs.count {
        case 1: return title
        case 2: return "\(title) and 1 other tab"
        default: return "\(title) and \(tabs.count - 1) other tabs"
        }
    }

    /// "Close group": every tab of the group; the window goes with its last tab.
    static func closeGroup(_ group: TabGroup, in controller: BrowserWindowController) {
        let model = controller.model
        let tabs = model.tabs(in: group)
        guard !tabs.isEmpty else { return }
        model.undoNote("Close Group")
        // Closing the selected group's tabs one by one would expand the group
        // through each selection; select a tab outside it first (Chrome).
        if let selected = model.selectedTab, selected.groupID == group.id,
           let outside = model.nearestTab(outside: group, from: selected) {
            model.select(outside)
        }
        for tab in tabs where model.contains(tab) { model.close(tab) }
        controller.closeIfOutOfTabs()
    }

    /// "Move group to new window": same name, color and collapse state in a new window.
    @discardableResult
    static func moveGroupToNewWindow(_ group: TabGroup, from controller: BrowserWindowController,
                                     frame: NSRect? = nil) -> BrowserWindowController? {
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        let model = controller.model
        let tabs = model.tabs(in: group)
        guard !tabs.isEmpty else { return nil }
        // Same data store as the tabs' web views: private group included.
        let newModel = BrowserModel(isPrivate: model.isPrivate, privateGroup: model.privateGroup)
        let wasSelected = tabs.first { $0 === model.selectedTab }
        let record = group.record
        for tab in tabs { model.release(tab) }
        for tab in tabs { tab.groupID = nil; newModel.insert(tab, select: false) }
        // Arc inserts new tabs first: keep the group's order.
        newModel.currentSpace.tabs = tabs
        let made = newModel.createGroup(with: tabs, title: record.title, color: record.color, id: record.id)
        made.surface = record.surface ?? .color
        made.icon = record.icon
        newModel.select(wasSelected ?? tabs[0])
        model.pruneGroups()
        model.groupsDidChange()
        let window = app.openWindow(model: newModel, frame: frame ?? controller.window?.frame.offsetBy(dx: 30, dy: -30))
        controller.closeIfOutOfTabs()
        return window
    }

    /// Moves `group` (all its tabs, name, color) from `source` into `target`'s
    /// strip at `index` (into the target's normal tabs). Used by dragging a group
    /// chip onto another window.
    static func moveGroup(_ group: TabGroup, from source: BrowserWindowController, to target: BrowserWindowController,
                          at index: Int, closesSource: Bool = true) {
        let model = source.model
        let tabs = model.tabs(in: group)
        guard !tabs.isEmpty, BraveTearOff.canMove(from: model, to: target.model) else { return }
        let record = group.record
        let wasSelected = tabs.contains { $0 === model.selectedTab }
        let empties = model.allTabs.count == tabs.count
        for tab in tabs { model.release(tab) }
        model.pruneGroups()
        let destination = target.model
        // Never in the middle of another group: snap to that group's end.
        let insertAt = destination.groupBoundary(atOrAfter: index)
        var position = insertAt
        for tab in tabs {
            tab.groupID = nil
            tab.kind = .normal
            destination.insert(tab, select: false)
            destination.move(tab, to: .tabs, index: position)
            position += 1
        }
        let moved = destination.createGroup(with: tabs, title: record.title, color: record.color, id: record.id)
        moved.surface = record.surface ?? .color
        moved.icon = record.icon
        if record.collapsed { destination.setCollapsed(moved, true) }
        // A collapsed group stays collapsed (selecting into it would expand it).
        if !record.collapsed || !wasSelected && destination.selectedTab == nil { destination.select(tabs[0]) }
        // (A live drag closes the emptied window itself, when the mouse is released.)
        guard closesSource else { return }
        if empties { source.window?.performClose(nil) } else { source.closeIfOutOfTabs() }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
    }

    /// Moves one tab into another window, at the end of its strip (context menu
    /// "Move tab to another window ▸ <window>"). It leaves its group.
    static func moveTab(_ tab: Tab, from source: BrowserWindowController, to target: BrowserWindowController) {
        let model = source.model
        guard model.contains(tab), BraveTearOff.canMove(from: model, to: target.model) else { return }
        let closesSource = model.allTabs.count == 1
        model.release(tab)
        tab.kind = .normal
        tab.homeURL = nil
        tab.groupID = nil
        target.model.insert(tab, select: true)
        if closesSource { source.window?.performClose(nil) } else { source.closeIfOutOfTabs() }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
    }

    /// Context-menu entries for `tab`: "Add tab to group" (submenu when
    /// other groups exist) and "Remove from group".
    static func menuItems(for tab: Tab, controller: BrowserWindowController) -> [NSMenuItem] {
        let model = controller.model
        var items: [NSMenuItem] = []
        let others = model.liveGroups.filter { $0.id != tab.groupID }
        let newGroup = { [weak controller] in
            // The tab may have closed (or moved) while the menu was open.
            guard let controller, controller.model.contains(tab) else { return }
            let group = controller.model.createGroup(with: [tab])
            (controller.chrome as? TabGroupChrome)?.renameGroup(group)
        }
        if others.isEmpty {
            items.append(ClosureMenuItem("Add tab to new group", icon: nil, handler: newGroup))
        } else {
            let sub = NSMenu(title: "Add tab to group")
            sub.autoenablesItems = false
            sub.addItem(ClosureMenuItem("New group", handler: newGroup))
            sub.addItem(.separator())
            for group in others {
                let item = ClosureMenuItem(displayName(group, in: model)) { [weak model] in
                    guard let model, model.contains(tab), model.groups.contains(where: { $0 === group }) else { return }
                    model.add(tab, to: group)
                }
                item.image = dot(group.color)
                sub.addItem(item)
            }
            let item = NSMenuItem(title: "Add tab to group", action: nil, keyEquivalent: "")
            item.submenu = sub
            items.append(item)
        }
        if tab.groupID != nil, model.group(for: tab) != nil {
            items.append(ClosureMenuItem("Remove from group") { [weak model] in
                guard let model, model.contains(tab) else { return }
                model.removeFromGroup(tab)
            })
        }
        return items
    }

    /// Other windows a tab of `controller` can move to (same data store).
    static func otherWindows(for controller: BrowserWindowController) -> [BrowserWindowController] {
        guard let app = NSApp.delegate as? AppDelegate else { return [] }
        return app.windows.filter { $0 !== controller && BraveTearOff.canMove(from: controller.model, to: $0.model) }
    }

    /// Chromium: "Move tab to new window", or with other windows open
    /// "Move tab to another window ▸ New window / <window titles>".
    static func moveToWindowItem(for tab: Tab, controller: BrowserWindowController) -> NSMenuItem {
        let model = controller.model
        let toNew = { [weak controller] in
            guard let controller, controller.model.contains(tab) else { return }
            moveTabToNewWindow(tab, from: controller)
        }
        let windows = otherWindows(for: controller)
        guard !windows.isEmpty else {
            let item = ClosureMenuItem("Move tab to new window", handler: toNew)
            item.isEnabled = model.stripTabs.count > 1
            return item
        }
        let sub = NSMenu(title: "Move tab to another window")
        sub.autoenablesItems = false
        sub.addItem(ClosureMenuItem("New window", handler: toNew))
        sub.items.last?.isEnabled = model.stripTabs.count > 1
        sub.addItem(.separator())
        for window in windows {
            let title = window.model.selectedTab.map { $0.isNewTabPage ? "New Tab" : $0.displayTitle } ?? AppInfo.name
            let count = window.model.stripTabs.count
            let name = count > 1 ? "\(title) and \(count - 1) other tab\(count == 2 ? "" : "s")" : title
            sub.addItem(ClosureMenuItem(name) { [weak controller, weak window] in
                guard let controller, let window else { return }
                moveTab(tab, from: controller, to: window)
            })
        }
        let item = NSMenuItem(title: "Move tab to another window", action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }

    static func moveTabToNewWindow(_ tab: Tab, from controller: BrowserWindowController) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let model = controller.model
        guard model.contains(tab), model.stripTabs.count > 1 || model.allTabs.count > 1 else { return }
        model.release(tab)
        let newModel = BrowserModel(isPrivate: model.isPrivate, privateGroup: model.privateGroup)
        tab.kind = .normal
        tab.homeURL = nil
        tab.groupID = nil
        newModel.insert(tab, select: true)
        app.openWindow(model: newModel, frame: controller.window?.frame.offsetBy(dx: 30, dy: -30))
        controller.closeIfOutOfTabs()
    }

    /// 12 pt color dot for menus.
    static func dot(_ color: TabGroupColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.dynamicColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}
