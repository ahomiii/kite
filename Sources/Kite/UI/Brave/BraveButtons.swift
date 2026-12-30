import AppKit

/// Toolbar / strip button: a Leo icon in a rounded hover square (spec §2.1:
/// 28×28, icon 20, radius 8, black 5 % hover). Layer-backed, no drawing.
/// Chromium feel: the hover highlight fades in/out and a press floods out
/// from the click point (short CA opacity/scale animations, only on state
/// changes); keyboard focus draws Brave's 2 pt `#5b67e8` ring.
@MainActor
class BraveButton: NSView {
    let iconLayer = IconLayer()
    var palette: BravePalette { didSet { needsDisplay = true } }
    var onClick: ((NSEvent) -> Void)?
    var onHoverEnter: (() -> Void)?
    /// Right-click or long-press menu (back/forward history).
    var menuProvider: (() -> NSMenu?)?
    var longPressShowsMenu = false
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true; if !isEnabled { setHovered(false) } } } }
    /// Panel open (e.g. downloads): icon turns blurple.
    var isActivated = false { didSet { if isActivated != oldValue { needsDisplay = true } } }
    var cornerRadius: CGFloat = 8 { didSet { inkClip.cornerRadius = cornerRadius; needsLayout = true } }
    var hoverColor: KeyPath<BravePalette, NSColor> = \.buttonHover
    var iconColor: KeyPath<BravePalette, NSColor> = \.toolbarIcon
    private(set) var icon: BraveIcons.Name
    private var iconSize: CGFloat
    private(set) var hovered = false
    private var pressed = false
    private var longPress: DispatchWorkItem?
    /// Ink drop: hover highlight + press ripple, clipped to the rounded shape.
    private let inkClip = CALayer()
    private let hoverInk = CALayer()
    private let rippleInk = CALayer()
    private let focusRing = CAShapeLayer()

    init(icon: BraveIcons.Name, iconSize: CGFloat = 20, palette: BravePalette, label: String) {
        self.icon = icon
        self.iconSize = iconSize
        self.palette = palette
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        inkClip.masksToBounds = true
        inkClip.cornerRadius = cornerRadius
        hoverInk.opacity = 0
        rippleInk.opacity = 0
        for ink in [hoverInk, rippleInk] { ink.actions = BraveButton.noActions; inkClip.addSublayer(ink) }
        inkClip.actions = BraveButton.noActions
        layer?.addSublayer(inkClip)
        layer?.addSublayer(iconLayer)
        focusRing.fillColor = nil
        focusRing.lineWidth = 2
        focusRing.isHidden = true
        focusRing.actions = BraveButton.noActions
        layer?.addSublayer(focusRing)
        iconLayer.set(icon, size: iconSize)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        toolTip = nil
    }

    required init?(coder: NSCoder) { fatalError() }

    static let noActions: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(),
                                                 "backgroundColor": NSNull(), "opacity": NSNull(), "transform": NSNull(),
                                                 "path": NSNull(), "cornerRadius": NSNull(), "hidden": NSNull()]

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setIcon(_ icon: BraveIcons.Name, size: CGFloat? = nil) {
        self.icon = icon
        if let size { iconSize = size }
        iconLayer.set(icon, size: iconSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            iconLayer.frame = CGRect(x: ((bounds.width - iconSize) / 2).rounded(), y: ((bounds.height - iconSize) / 2).rounded(),
                                     width: iconSize, height: iconSize)
            inkClip.frame = bounds
            hoverInk.frame = bounds
            focusRing.frame = bounds
            focusRing.path = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: max(0, cornerRadius - 1),
                                    cornerHeight: max(0, cornerRadius - 1), transform: nil)
        }
    }

    override func updateLayer() {
        let color = !isEnabled ? palette.toolbarIconDisabled : isActivated ? palette.toolbarIconActivated : palette[keyPath: iconColor]
        withoutAnimation {
            iconLayer.fillColor = color.cgColor
            hoverInk.backgroundColor = palette[keyPath: hoverColor].cgColor
            rippleInk.backgroundColor = palette.buttonPressed.cgColor
            focusRing.strokeColor = palette.focusRing.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    // MARK: Ink drop

    /// Fades the hover highlight (Chromium: ~200 ms in, ~250 ms out).
    private func setHovered(_ value: Bool) {
        guard value != hovered else { return }
        hovered = value
        fade(hoverInk, to: value && isEnabled ? 1 : 0, duration: value ? 0.16 : 0.25)
    }

    private func fade(_ layer: CALayer, to opacity: Float, duration: CFTimeInterval) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        guard from != opacity || layer.opacity != opacity else { return }
        layer.opacity = opacity
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = opacity
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "fade")
    }

    /// Press: a flood-fill ripple growing from the click point (Chromium's
    /// FloodFillInkDropRipple), held while pressed or while a menu is open.
    private func showRipple(at point: CGPoint?) {
        let center = point ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let dx = max(center.x, bounds.width - center.x), dy = max(center.y, bounds.height - center.y)
        let radius = (dx * dx + dy * dy).squareRoot()
        withoutAnimation {
            rippleInk.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
            rippleInk.cornerRadius = radius
            rippleInk.position = center
            rippleInk.opacity = 1
            rippleInk.transform = CATransform3DIdentity
        }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.2
        grow.toValue = 1
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0.4
        appear.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [grow, appear]
        group.duration = 0.2
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        rippleInk.add(group, forKey: "ripple")
    }

    private func hideRipple() {
        guard rippleInk.opacity > 0 else { return }
        fade(rippleInk, to: 0, duration: 0.2)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
        if isEnabled { onHoverEnter?() }
    }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        showRipple(at: convert(event.locationInWindow, from: nil))
        if longPressShowsMenu, menuProvider != nil {
            let work = DispatchWorkItem { [weak self] in self?.showMenu() }
            longPress = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    override func mouseUp(with event: NSEvent) {
        longPress?.cancel()
        longPress = nil
        guard pressed else { return }
        pressed = false
        hideRipple()
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?(event) }
    }

    override func mouseDragged(with event: NSEvent) {
        // Dragging down off a back/forward button opens the menu right away (Chrome).
        if longPressShowsMenu, longPress != nil, convert(event.locationInWindow, from: nil).y > bounds.maxY {
            longPress?.cancel()
            showMenu()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if menuProvider != nil { showMenu() } else { super.rightMouseDown(with: event) }
    }

    func showMenu() {
        longPress = nil
        pressed = false
        guard let menu = menuProvider?() else { hideRipple(); return }
        popUp(menu)
    }

    /// Pops `menu` below the button with the pressed look while it is open.
    func popUp(_ menu: NSMenu) {
        if rippleInk.opacity == 0 { showRipple(at: nil) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        pressed = false
        hideRipple()
        setHovered(window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false)
    }

    // MARK: Keyboard (Full Keyboard Access: Tab focuses toolbar buttons)

    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled && !KeyboardFocus.isMouseDown }
    override var canBecomeKeyView: Bool { isEnabled && !isHidden && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}

    override func becomeFirstResponder() -> Bool {
        setKeyboardFocused(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        setKeyboardFocused(false)
        return true
    }

    func setKeyboardFocused(_ focused: Bool) {
        withoutAnimation { focusRing.isHidden = !focused }
    }

    override func keyDown(with event: NSEvent) {
        // Space / Return activate, like Chromium's buttons; ↓ opens a menu.
        switch event.charactersIgnoringModifiers {
        case " ", "\r":
            showRipple(at: nil)
            onClick?(event)
            hideRipple()
        case String(UnicodeScalar(NSDownArrowFunctionKey)!) where menuProvider != nil:
            showMenu()
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        // Not `NSApp.currentEvent`: its (stale) modifier flags could turn the press
        // into a ⌘-click (new tab) or ⇧-click. VoiceOver presses are plain clicks.
        onClick?(NSEvent.plainClick(in: window))
        return true
    }
}

/// Downloads toolbar button with Chromium's progress ring while active.
@MainActor
final class BraveDownloadsButton: BraveButton {
    private let ring = CAShapeLayer()
    private let track = CAShapeLayer()
    var progress: Double? { didSet { updateRing() } }

    init(palette: BravePalette) {
        super.init(icon: .download, palette: palette, label: "Downloads")
        for shape in [track, ring] {
            shape.fillColor = nil
            shape.lineWidth = 2
            shape.lineCap = .round
            layer?.addSublayer(shape)
        }
        ring.strokeEnd = 0
        track.isHidden = true
        ring.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        withoutAnimation {
            let rect = bounds.insetBy(dx: 3, dy: 3)
            let path = CGPath(ellipseIn: rect, transform: nil)
            for shape in [track, ring] { shape.frame = bounds; shape.path = path }
            // Start at 12 o'clock, clockwise in the flipped layer.
            ring.transform = CATransform3DIdentity
            var rotate = CGAffineTransform(translationX: bounds.midX, y: bounds.midY).rotated(by: -.pi / 2)
                .translatedBy(x: -bounds.midX, y: -bounds.midY)
            ring.path = path.copy(using: &rotate)
        }
    }

    private func updateRing() {
        withoutAnimation {
            ring.isHidden = progress == nil
            track.isHidden = progress == nil
            ring.strokeEnd = CGFloat(progress ?? 0)
        }
        let size: CGFloat = progress == nil ? 20 : 14
        if iconLayer.frame.width != size { setIcon(.download, size: size) }
    }

    override func updateLayer() {
        super.updateLayer()
        withoutAnimation {
            ring.strokeColor = palette.toolbarIconActivated.cgColor
            track.strokeColor = palette.toolbarIcon.withAlphaComponent(0.2).cgColor
        }
    }
}

extension NSEvent {
    /// A modifier-free left click, for actions triggered without a mouse event
    /// (accessibility presses).
    @MainActor static func plainClick(in window: NSWindow?) -> NSEvent {
        NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 0) ?? NSEvent()
    }
}
