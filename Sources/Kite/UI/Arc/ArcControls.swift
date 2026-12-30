import AppKit

typealias ArcHoverView = HoverView
typealias ArcIconLayer = SymbolLayer
typealias ArcFlippedView = FlippedLayerView

/// Arc dims the three window controls as a group until hovered. The standard
/// buttons retain their hit regions, actions, accessibility and system menus.
final class ArcWindowControls: NSView {
    private var buttons: [NSButton] = []
    private var hovered = false

    func attach(to window: NSWindow, in sidebar: NSView) {
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let controls = types.compactMap { window.standardWindowButton($0) }
        guard controls.count == 3 else { detach(); return }
        if controls != buttons || superview !== sidebar {
            detach()
            buttons = controls
            sidebar.addSubview(self)
        }
        let diameter = min(controls[0].frame.width, controls[0].frame.height)
        let pitch = controls[1].frame.midX - controls[0].frame.midX
        frame = NSRect(x: ArcMetrics.trafficLightX - diameter / 2, y: ArcMetrics.navCenterY - diameter / 2,
                       width: 2 * pitch + diameter, height: diameter)
        updateHover(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    func detach() {
        for button in buttons { button.layer?.opacity = 1 }
        buttons.removeAll()
        removeFromSuperview()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { updateHover(true) }
    override func mouseExited(with event: NSEvent) { updateHover(false) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updateHover(_ inside: Bool) {
        hovered = inside
        CATransaction.arcWithoutAnimation {
            for button in buttons {
                if button.layer == nil { button.wantsLayer = true }
                button.layer?.opacity = inside ? 1 : 0
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !hovered else { return }
        // ARCUI.DimmedWindowControls, composited at 10% in light and 33% in dark.
        let ink = effectiveAppearance.arcIsDark ? NSColor(arcHex: 0xF3F3EA, alpha: 0.33) : NSColor.black.withAlphaComponent(0.10)
        ink.setFill()
        let diameter = bounds.height
        let pitch = (bounds.width - diameter) / 2
        for index in buttons.indices {
            NSBezierPath(ovalIn: NSRect(x: CGFloat(index) * pitch, y: 0, width: diameter, height: diameter)).fill()
        }
    }
}

/// Borderless icon button in Arc's style: glyph tinted with the sidebar ink, a
/// rounded hover fill, disabled at 22% ink.
class ArcIconButton: ArcHoverView {
    let glyph = ArcIconLayer()
    var onClick: (() -> Void)?
    var onHoverEnter: (() -> Void)?
    /// Right-click / long-press menu.
    var menuProvider: (() -> NSMenu?)?
    var tintColor: NSColor = ArcColor.navIcon { didSet { needsDisplay = true } }
    /// The glyph's color under the pointer (nil: `tintColor`).
    var hoverTintColor: NSColor? { didSet { needsDisplay = true } }
    var disabledTintColor: NSColor = ArcColor.navIconDisabled
    var hoverColor: NSColor? = ArcColor.itemHovered
    var pressedColor: NSColor? = ArcColor.itemPressed
    var cornerRadius: CGFloat = 6
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    /// A dragged tab would be dropped here (space icons).
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true } } }
    private var symbol: (String, CGFloat, NSFont.Weight)?

    init(symbol name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) {
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        layer?.addSublayer(glyph)
        setSymbol(name, size: size, weight: weight)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) {
        symbol = (name, size, weight)
        glyph.setSymbol(name, size: size, weight: weight, scale: window?.backingScaleFactor ?? 2)
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let (name, size, weight) = symbol {
            glyph.setSymbol(name, size: size, weight: weight, scale: window?.backingScaleFactor ?? 2)
        }
    }

    override func layout() {
        super.layout()
        CATransaction.arcWithoutAnimation { glyph.frame = bounds }
    }

    override func updateLayer() {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        let fill: NSColor? = isDropTarget ? ArcColor.dragHint : !isEnabled ? nil : isPressed ? pressedColor
            : isHovered ? hoverColor : nil
        layer?.backgroundColor = fill?.cgColor
        let tint = isHovered ? hoverTintColor ?? tintColor : tintColor
        glyph.tint = (isEnabled ? (isDropTarget ? ArcColor.titleSelected : tint) : disabledTintColor).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden ? nil : super.hitTest(point)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { onHoverEnter?() }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.clickCount == 1, menuProvider != nil, event.modifierFlags.contains(.control) {
            rightMouseDown(with: event); return
        }
        setPressed(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setPressed(inside)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let onClick else { return false }
        onClick()
        return true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menuProvider?() else { super.rightMouseDown(with: event); return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// The ☰ button of Arc's nav row: opens Brave's app menu (AppMenu.build, the same
/// items) under the glyph on mouse down, keeping the pressed fill while it is open.
final class ArcMenuButton: ArcIconButton {
    /// Builds the menu each time (items reflect the current tab, zoom, etc.).
    var menuBuilder: (() -> NSMenu?)?
    /// The menu is open (tests).
    private(set) var isMenuOpen = false

    init() {
        super.init(symbol: "line.3.horizontal", size: 16)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuButton)
        setAccessibilityLabel("Menu")
        toolTip = "Menu"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        showMenu()
    }

    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) { showMenu() }

    override func accessibilityPerformPress() -> Bool { showMenu(); return true }
    override func accessibilityPerformShowMenu() -> Bool { showMenu(); return true }

    func showMenu() {
        guard !isMenuOpen, let menu = menuBuilder?() else { return }
        isMenuOpen = true
        setPressed(true)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        isMenuOpen = false
        setPressed(false)
        setHovered(window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false)
    }
}

/// Single-line, vertically centred label truncated with an ellipsis (Arc's
/// tab, folder and split titles; Arc 1.174 uses "…", not a fade).
final class ArcTitleLabel: NSView {
    private let field = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.drawsBackground = false
        field.isSelectable = false
        addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var font: NSFont? {
        get { field.font }
        set { field.font = newValue; needsLayout = true }
    }

    var textColor: NSColor? {
        get { field.textColor }
        set { field.textColor = newValue }
    }

    var stringValue: String {
        get { field.stringValue }
        set { if newValue != field.stringValue { field.stringValue = newValue } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let height = ceil(field.font.map { $0.ascender - $0.descender + $0.leading } ?? 17) + 1
        field.frame = NSRect(x: 0, y: floor((bounds.height - height) / 2), width: bounds.width, height: height)
    }
}

extension NSView {
    /// Arc drags the window from empty sidebar areas; double-click zooms (or
    /// minimizes, per the system setting).
    func arcDragWindow(with event: NSEvent) { TitlebarDragRegion.dragWindow(with: event, in: window) }
}

