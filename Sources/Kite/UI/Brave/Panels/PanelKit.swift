import AppKit

// Shared building blocks for the Brave panels: the bubble window, colors,
// labels, toggles, rows and small helpers. Everything is plain AppKit and
// layer-backed; nothing here runs while no panel is open.

// MARK: - Colors used only by panels (Leo tokens, docs/brave-ui-spec.md §7)

@MainActor
enum PanelColors {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1, darkAlpha: CGFloat? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(kiteHex: isDark ? dark : light, alpha: isDark ? (darkAlpha ?? alpha) : alpha)
        }
    }

    /// Bubble surface (`container.background`).
    static let background = dynamic(0xFFFFFF, 0x1C1C1D)
    /// Shields header and other raised sections (`neutral[10]` / neutral 15).
    static let header = dynamic(0xF2F2F3, 0x252527)
    /// Shields footer (`page.background`).
    static let footer = dynamic(0xFAFAFB, 0x141415)
    static let divider = dynamic(0xE4E4E5, 0x303032)
    /// 1 pt outline around the bubble.
    static let outline = dynamic(0x000000, 0xFFFFFF, alpha: 0.10, darkAlpha: 0.12)
    /// Row hover / selection.
    static let rowHover = dynamic(0x000000, 0xFFFFFF, alpha: 0.06, darkAlpha: 0.10)
    static let rowSelected = dynamic(0x000000, 0xFFFFFF, alpha: 0.09, darkAlpha: 0.12)
    /// Favicon tile behind tab-search rows.
    static let faviconTile = dynamic(0xF2F2F3, 0x252527)
    /// Outlined controls (dropdowns, text fields).
    static let controlBorder = dynamic(0xE4E4E5, 0x39393B)
    static let chip = dynamic(0xF2F2F3, 0x303032)
    /// Knob of a switched-on toggle (`schemes.on-primary`).
    static let onAccent = dynamic(0xFFFFFF, 0x1F2252)
    static let outlinedButtonBorder = dynamic(0xC2C7F2, 0x3B3F73)
    static let warning = dynamic(0xC6380D, 0xFF9B7A)
}

// MARK: - Bubble window

/// Borderless child panel styled like Brave's bubbles: rounded corners, 1 pt
/// outline, system shadow, no arrow. Closes on Escape, on a click outside, when
/// the app deactivates and when its parent window closes. One instance is
/// kept per panel type and reused.
@MainActor
final class BubbleWindow: NSPanel {
    enum Alignment { case leading, trailing, center }

    let surface = SurfaceView()
    /// Called after the bubble went away (any reason).
    var onClose: (() -> Void)?
    var closesOnOutsideClick = true
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private weak var parentRef: NSWindow?
    private var anchorRect = NSRect.zero

    init(radius: CGFloat = 12) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        surface.radius = radius
        surface.fill = PanelColors.background
        surface.border = PanelColors.outline
        contentView = surface
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var isShown: Bool { isVisible }

    /// Shows `content` (sized by its frame) under `anchor`.
    func show(_ content: NSView, below anchor: NSView, alignment: Alignment, offset: CGFloat = 0,
              appearance: NSAppearance? = nil) {
        guard let window = anchor.window else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        show(content, at: rect, in: window, alignment: alignment, offset: offset, appearance: appearance)
    }

    /// Shows `content` under a rectangle given in screen coordinates.
    func show(_ content: NSView, at anchorRect: NSRect, in parent: NSWindow, alignment: Alignment,
              offset: CGFloat = 0, appearance: NSAppearance? = nil, makeKey: Bool = true) {
        if isVisible || parentRef != nil {
            // Closing the previous presentation must not run the callback the caller
            // just set for this one (panels dismiss first to run their old one).
            let callback = onClose
            onClose = nil
            dismiss()
            onClose = callback
        }
        self.appearance = appearance ?? parent.effectiveAppearance
        surface.subviews.forEach { $0.removeFromSuperview() }
        let size = content.frame.size
        content.frame.origin = .zero
        surface.addSubview(content)
        var x: CGFloat
        switch alignment {
        case .leading: x = anchorRect.minX
        case .trailing: x = anchorRect.maxX - size.width
        case .center: x = anchorRect.midX - size.width / 2
        }
        var y = anchorRect.minY - offset - size.height
        if !AppDelegate.isBackground, let screen = parent.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            x = min(max(x, visible.minX + 4), visible.maxX - size.width - 4)
            if y < visible.minY + 4 { y = visible.minY + 4 }
        }
        setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: false)
        parent.addChildWindow(self, ordered: .above)
        parentRef = parent
        self.anchorRect = anchorRect
        // Background test mode: never take focus.
        if makeKey && !AppDelegate.isBackground { makeKeyAndOrderFront(nil) } else { orderFront(nil) }
        invalidateShadow()
        install(parent: parent)
    }

    /// Resizes keeping the top edge fixed (for expanding sections).
    func setContentHeight(_ height: CGFloat, animate: Bool = false) {
        var frame = self.frame
        let top = frame.maxY
        frame.size.height = height
        frame.origin.y = top - height
        setFrame(frame, display: true, animate: animate)
        invalidateShadow()
    }

    private func install(parent: NSWindow) {
        removeMonitors()
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.closesOnOutsideClick, event.window !== self else { return event }
            // Menus opened from inside the bubble (popup buttons) are not "outside".
            if let window = event.window, NSStringFromClass(type(of: window)).contains("Menu") { return event }
            // A click on the button that opened the bubble only closes it (Chrome's toggle).
            if let window = event.window, window === self.parentRef,
               self.anchorRect.contains(window.convertPoint(toScreen: event.locationInWindow)) {
                self.dismiss()
                return nil
            }
            self.dismiss()
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self, event.keyCode == 53 else { return event }
            self.dismiss()
            return nil
        } as Any)
        if !AppDelegate.isBackground, let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }) { monitors.append(global) }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        })
        observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        })
        observers.append(center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        })
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    /// Escape inside text fields arrives as cancelOperation.
    override func cancelOperation(_ sender: Any?) { dismiss() }

    func dismiss() {
        guard isVisible || parentRef != nil else { return }
        removeMonitors()
        let parent = parentRef
        parentRef = nil
        parent?.removeChildWindow(self)
        orderOut(nil)
        surface.subviews.forEach { $0.removeFromSuperview() }
        if let parent, parent.isVisible, NSApp.isActive, !AppDelegate.isBackground { parent.makeKey() }
        let callback = onClose
        onClose = nil
        callback?()
    }
}

// MARK: - Views

/// Layer-backed view with a dynamic fill, border and corner radius that
/// re-resolve on appearance changes.
class SurfaceView: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var fill: NSColor? { didSet { needsDisplay = true } }
    var border: NSColor? { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 1 { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    convenience init(fill: NSColor?, radius: CGFloat = 0, border: NSColor? = nil) {
        self.init(frame: .zero)
        self.fill = fill
        self.radius = radius
        self.border = border
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.backgroundColor = fill?.cgColor
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.masksToBounds = radius > 0
        layer.borderColor = border?.cgColor
        layer.borderWidth = border == nil ? 0 : borderWidth
    }
}

/// A row that highlights on hover and runs `action` on click. VoiceOver sees
/// one button (label set by the caller) that it can press.
class HoverRow: SurfaceView {
    var action: (() -> Void)?
    var hoverColor: NSColor = PanelColors.rowHover
    var isSelected = false { didSet { refresh() } }
    var onHover: ((Bool) -> Void)?
    var onPress: (() -> Void)?
    private(set) var isHovered = false
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool {
        guard let action else { return false }
        action()
        return true
    }

    override func accessibilityLabel() -> String? {
        if let label = super.accessibilityLabel(), !label.isEmpty { return label }
        // Fallback: the row's visible text.
        let texts = subviews.compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: ", ")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; refresh(); onHover?(true) }
    override func mouseExited(with event: NSEvent) { isHovered = false; refresh(); onHover?(false) }
    override func mouseDown(with event: NSEvent) { onPress?() }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() { fill = isSelected ? PanelColors.rowSelected : (isHovered ? hoverColor : nil) }
}

/// Image view that never intercepts clicks (so rows under it get them).
final class PassiveImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PassiveLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Pill button: filled (accent) or outlined.
final class PillButton: NSControl {
    enum Style { case filled, outlined }
    var onClick: (() -> Void)?
    private let style: Style
    private let title: String
    private let label = PassiveLabel(labelWithString: "")
    private var hovered = false
    private var area: NSTrackingArea?

    init(_ title: String, style: Style, font: NSFont = .systemFont(ofSize: 13, weight: .semibold)) {
        self.style = style
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        label.stringValue = title
        label.font = font
        label.alignment = .center
        label.textColor = style == .filled ? PanelColors.onAccent : BraveTheme.textInteractive
        addSubview(label)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let h = label.fittingSize.height
        label.frame = NSRect(x: 4, y: (bounds.height - h) / 2, width: bounds.width - 8, height: h)
        // updateLayer may have run before the button got its size.
        layer?.cornerRadius = bounds.height / 2
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = bounds.height / 2
        switch style {
        case .filled:
            layer.backgroundColor = BraveTheme.accent.cgColor
            layer.borderWidth = 0
            layer.opacity = hovered ? 0.9 : 1
        case .outlined:
            layer.backgroundColor = (hovered ? PanelColors.rowHover : NSColor.clear).cgColor
            layer.borderColor = PanelColors.outlinedButtonBorder.cgColor
            layer.borderWidth = 1
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area!)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// Small borderless icon button (close X, back arrow, …) with a round hover.
final class IconButton: NSControl {
    var onClick: (() -> Void)?
    let imageView = PassiveImageView()
    private var hovered = false
    private var area: NSTrackingArea?
    var tint: NSColor = BraveTheme.icon { didSet { imageView.contentTintColor = tint } }

    init(icon: BraveIcons.Name, size: CGFloat = 24, iconSize: CGFloat = 16, label: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        imageView.image = BraveIcons.image(icon, size: iconSize)
        imageView.contentTintColor = tint
        imageView.imageScaling = .scaleNone
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        toolTip = label
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = 6
        layer?.backgroundColor = (hovered ? PanelColors.rowHover : NSColor.clear).cgColor
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { if isEnabled { onClick?() }; return isEnabled }
}

// MARK: - Helpers

/// A model observer registration that remembers its model, so it is always
/// removed from the model it was added to (panels move between windows).
@MainActor
struct ModelObservation {
    private weak var model: BrowserModel?
    private let token: BrowserModel.Token

    init(_ model: BrowserModel, _ handler: @escaping (ModelEvent) -> Void) {
        self.model = model
        token = model.observe(handler)
    }

    func cancel() { model?.removeObserver(token) }
}

@MainActor
enum Icons {
    /// The tab's favicon, else a cached one for its URL, else nil.
    static func favicon(for tab: Tab) -> NSImage? {
        tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url)
    }
}

@MainActor
func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor? = nil, lines: Int = 1) -> PassiveLabel {
    let label = PassiveLabel(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color ?? BraveTheme.textPrimary
    label.maximumNumberOfLines = lines
    label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    label.cell?.truncatesLastVisibleLine = true
    return label
}

@MainActor
func makeIcon(_ icon: BraveIcons.Name, size: CGFloat, tint: NSColor? = nil) -> PassiveImageView {
    let view = PassiveImageView()
    view.image = BraveIcons.image(icon, size: size)
    view.contentTintColor = tint ?? BraveTheme.icon
    view.imageScaling = .scaleNone
    return view
}

extension NSView {
    /// Places `view` centered vertically on `midY` at `x` with its fitting size (or `size`).
    func place(_ view: NSView, x: CGFloat, midY: CGFloat, size: NSSize? = nil) {
        let s = size ?? view.fittingSize
        if view.superview !== self { addSubview(view) }
        view.frame = NSRect(x: x, y: (midY - s.height / 2).rounded(), width: s.width, height: s.height)
    }
}

/// Menu item that runs a closure (it is its own target).
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command],
         icon: BraveIcons.Name? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        MainActor.assumeIsolated { Shortcuts.remapHint(self) }   // the key that command has now (Settings ▸ Keyboard shortcuts)
        target = self
        if let icon { image = BraveIcons.image(icon, size: 16) }
    }

    required init(coder: NSCoder) { fatalError() }

    @objc func fire() { handler() }
}

/// Submenu filled when it opens (history, bookmarks).
final class LazyMenu: NSMenu, NSMenuDelegate {
    private let builder: (NSMenu) -> Void

    init(title: String, builder: @escaping (NSMenu) -> Void) {
        self.builder = builder
        super.init(title: title)
        delegate = self
        autoenablesItems = false
    }

    required init(coder: NSCoder) { fatalError() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        builder(menu)
    }
}

/// "8 secs ago", "3 mins ago", like Brave's tab search.
func relativeTime(since date: Date, now: Date = Date()) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    func unit(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many) ago" }
    if seconds < 60 { return unit(seconds, "sec", "secs") }
    if seconds < 3600 { return unit(seconds / 60, "min", "mins") }
    if seconds < 86400 { return unit(seconds / 3600, "hour", "hours") }
    return unit(seconds / 86400, "day", "days")
}

/// Host without "www.".
func displayHost(_ url: URL?) -> String {
    guard let host = url?.host else { return url?.absoluteString ?? "" }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

extension IconButton {
    /// SF Symbol names used by Features/, mapped to Leo icons where Leo has one.
    private static let leo: [String: BraveIcons.Name] = [
        "plus": .plus, "xmark": .close, "bookmark": .bookmarks, "book": .bookmarks,
        "clock": .history, "clock.arrow.circlepath": .history,
    ]

    convenience init(symbol: String, size: CGFloat, pointSize: CGFloat, label: String) {
        if let name = Self.leo[symbol] {
            self.init(icon: name, size: size, iconSize: pointSize + 1, label: label)
        } else {
            self.init(icon: .globe, size: size, iconSize: pointSize, label: label)
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(config)
        }
    }
}

/// SF Symbol variant for Features/ (permission kinds etc.).
@MainActor
func makeIcon(_ symbol: String, size: CGFloat, tint: NSColor? = nil) -> PassiveImageView {
    let view = PassiveImageView()
    view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .regular))
    view.contentTintColor = tint ?? BraveTheme.icon
    view.imageScaling = .scaleNone
    return view
}

/// SF Symbol image for menus (Features/ items without a Leo equivalent).
@MainActor
func menuSymbol(_ symbol: String) -> NSImage? {
    NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
}

extension ClosureMenuItem {
    convenience init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command],
                     symbol: String, handler: @escaping () -> Void) {
        self.init(title, key: key, modifiers: modifiers, icon: nil, handler: handler)
        image = menuSymbol(symbol)
    }
}

extension AppMenu {
    static func submenuItem(_ title: String, symbol: String, _ submenu: NSMenu) -> NSMenuItem {
        let item = submenuItem(title, icon: nil, submenu)
        item.image = menuSymbol(symbol)
        return item
    }
}
