import AppKit
import WebKit

/// Brave-style password UI: the "Save password?" / "Update password?" bubble and
/// the autofill dropdown under a focused login field. Both are small child windows
/// of the browser window, built only when shown.
@MainActor
enum PasswordUI {
    enum Suggestion {
        case login(Login, related: Bool)
        case generate(String)
        case address(SavedAddress)
        /// `site`: the payment provider's frame it would go to, when that isn't the page itself.
        case card(SavedCard, site: String?)
        case manage(String)
    }

    private(set) static var prompt: PasswordBubble?
    private static var dropdown: Dropdown?

    /// Shows the save/update bubble near the top-right of the web content, or under
    /// `anchor` (e.g. the omnibox key icon) when given. Replaces any open bubble.
    static func showSavePrompt(_ request: PasswordSaveRequest, controller: BrowserWindowController, anchor: NSView? = nil) {
        show(SavePrompt(request: request, controller: controller), anchor: anchor)
    }

    static func show(_ bubble: PasswordBubble, anchor: NSView? = nil) {
        // The new bubble is the prompt before the old one closes: an autofill bubble's close
        // offers the next pending item (AutofillManager.offer), which must see a prompt open
        // rather than show a second bubble that this one would then cover and orphan.
        let previous = prompt
        prompt = bubble
        previous?.close()
        hideDropdown()
        bubble.show(anchor: anchor)
    }

    fileprivate static func promptDidClose(_ bubble: PasswordBubble) { if prompt === bubble { prompt = nil } }

    /// `fieldRect`: the field in the top frame's viewport, CSS px; `frame`: the frame it is in, nil for
    /// the main frame. Returns false when it cannot be shown (web view not in a window).
    static func showDropdown(_ items: [Suggestion], fieldRect: NSRect, in webView: WKWebView, frame: PageFrame? = nil,
                             manage: String = "Manage passwords…", onChoose: @escaping (Suggestion) -> Void) -> Bool {
        hideDropdown()
        guard let window = webView.window, let (controller, _) = PasswordManager.locate(webView) else { return false }
        let menu = Dropdown(items: items + [.manage(manage)], webView: webView, frame: frame, controller: controller, onChoose: onChoose)
        guard menu.show(fieldRect: fieldRect, parent: window) else { return false }
        dropdown = menu
        return true
    }

    /// A click or Enter this soon after the list appeared or moved was meant for what was there
    /// before (a page can place its field so that the list opens under the pointer). Like Chrome.
    static let earlyInput: TimeInterval = 0.5

    static var isDropdownShown: Bool { dropdown != nil }
    static var dropdownPanel: NSPanel? { dropdown?.panel }

    static func hideDropdown() {
        dropdown?.close()
        dropdown = nil
    }

    /// Arrow keys / Enter forwarded by the content script. Returns the highlighted row.
    static func dropdownKey(_ key: String) -> Int {
        guard let dropdown else { return -1 }
        switch key {
        case "ArrowDown": dropdown.move(1)
        case "ArrowUp": dropdown.move(-1)
        case "Enter":
            guard dropdown.accepts(ProcessInfo.processInfo.systemUptime) else { break }
            dropdown.chooseHighlighted()
            return -1
        default: break
        }
        return dropdown.highlighted
    }
}

// MARK: - Colors (Leo tokens)

@MainActor
enum PasswordColors {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
    static let container = dynamic(0xFFFFFF, 0x1C1C1D)
    static let menu = dynamic(0xFFFFFF, 0x252527)
    static let hover = dynamic(0xF2F2F3, 0x39393B)
    static let text = dynamic(0x1C1C1D, 0xE4E4E5)
    static let secondary = dynamic(0x464649, 0xC9C9CA)
    static let tertiary = dynamic(0x78787C, 0x909093)
    static let accent = dynamic(0x434FCF, 0xBCC6F3)
    static let onAccent = dynamic(0xFFFFFF, 0x1C1C1D)
    static let field = dynamic(0xFFFFFF, 0x141415)
    static let border = dynamic(0xC9C9CA, 0x464649)
    static let divider = dynamic(0xE4E4E5, 0x303032)
}

/// Layer-backed view whose colors follow light/dark.
class PasswordBox: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }

    init(fill: NSColor?, stroke: NSColor? = nil, radius: CGFloat = 0) {
        self.fill = fill
        self.stroke = stroke
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill?.cgColor
            layer?.borderColor = stroke?.cgColor
            layer?.borderWidth = stroke == nil ? 0 : 1
            layer?.cornerRadius = radius
        }
    }
}

/// Leo-style button: filled (primary) or outlined (secondary).
final class PasswordButton: NSButton {
    private let primary: Bool
    init(_ title: String, primary: Bool, target: AnyObject?, action: Selector) {
        self.primary = primary
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        font = .systemFont(ofSize: 13, weight: .semibold)
        updateTitle()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributedTitle.size().width) + 32, height: 32)
    }
    override func viewDidChangeEffectiveAppearance() { updateTitle() }
    private func updateTitle() {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: font ?? .systemFont(ofSize: 13), .foregroundColor: primary ? PasswordColors.onAccent : PasswordColors.accent])
    }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = 8
            layer?.backgroundColor = primary ? PasswordColors.accent.cgColor : NSColor.clear.cgColor
            layer?.borderColor = PasswordColors.border.cgColor
            layer?.borderWidth = primary ? 0 : 1
        }
    }
}

private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    return field
}

// MARK: - Save bubble

private final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { (delegate as? PasswordBubble)?.close() }
}

/// A bubble at the top right of the page (or under an anchor) offering to save something.
/// Subclasses put their content in `panel`.
@MainActor
class PasswordBubble: NSObject, NSWindowDelegate {
    weak var controller: BrowserWindowController?
    weak var webView: WKWebView?
    let panel: NSPanel = BubblePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private var token: BrowserModel.Token?
    private var monitor: Any?
    private var windowObserver: NSObjectProtocol?
    private(set) var closed = false

    init(controller: BrowserWindowController, webView: WKWebView?) {
        self.controller = controller
        self.webView = webView
        super.init()
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
    }

    func show(anchor: NSView?) {
        guard let controller, let parent = controller.window else { return }
        let size = panel.frame.size
        let origin: NSPoint
        if let anchor, let anchorWindow = anchor.window {
            let rect = anchorWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            origin = NSPoint(x: rect.maxX - size.width + 8, y: rect.minY - 4 - size.height)
        } else {
            let container = controller.webContainer
            let rect = parent.convertToScreen(container.convert(container.bounds, to: nil))
            origin = NSPoint(x: rect.maxX - size.width - 12, y: rect.maxY - size.height - 8)
        }
        panel.setFrameOrigin(origin)
        panel.appearance = parent.effectiveAppearance
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)

        token = controller.model.observe { [weak self] event in
            if case .selection = event { self?.close() }
        }
        // A click anywhere else in the browser window dismisses the bubble; the offer
        // stays available (PasswordManager.offer(for:)) for the omnibox key icon.
        // Weak: the monitor lives until `close`, and must not keep the window alive.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak parent] event in
            if let self, let parent, event.window === parent { self.close() }
            return event
        }
        // The browser window closing takes the bubble (and its references) with it.
        windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: parent,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let token { controller?.model.removeObserver(token) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        // Leave focus where the user was: the page.
        if let webView, let window = webView.window, window.firstResponder === window || window.firstResponder == nil {
            window.makeFirstResponder(webView)
        }
        PasswordUI.promptDidClose(self)
    }

    /// Buttons at the bottom right, the main one last. Sets the panel's content.
    func finish(_ root: NSView, buttons: [PasswordButton], at y: CGFloat) {
        let w = root.frame.width, pad: CGFloat = 20
        var x = w - pad
        for button in buttons.reversed() {
            let size = button.intrinsicContentSize
            x -= size.width
            button.frame = NSRect(x: x, y: y, width: size.width, height: 32)
            root.addSubview(button)
            x -= 8
        }
        root.frame = NSRect(x: 0, y: 0, width: w, height: y + 32 + pad)
        panel.setContentSize(root.frame.size)
        panel.contentView = root
        panel.initialFirstResponder = buttons.last
    }

    /// The bubble's background with its heading and close button.
    func makeRoot(_ title: String, width w: CGFloat = 340) -> NSView {
        let pad: CGFloat = 20
        let root = PasswordBox(fill: PasswordColors.container, stroke: PasswordColors.divider, radius: 12)
        root.frame.size.width = w
        let heading = label(title, size: 15, weight: .semibold, color: PasswordColors.text)
        heading.frame = NSRect(x: pad, y: 18, width: w - pad * 2 - 28, height: 20)
        root.addSubview(heading)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")!, target: self, action: #selector(dismiss))
        close.isBordered = false
        close.contentTintColor = PasswordColors.secondary
        close.frame = NSRect(x: w - pad - 20, y: 16, width: 24, height: 24)
        root.addSubview(close)
        return root
    }

    /// A wrapped line of text; returns where the next one goes.
    func addText(_ text: String, to root: NSView, at y: CGFloat) -> CGFloat {
        let field = label(text, size: 13, color: PasswordColors.secondary), width = root.frame.width - 40
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 3
        field.preferredMaxLayoutWidth = width
        let height = ceil(field.sizeThatFits(NSSize(width: width, height: 100)).height)
        field.frame = NSRect(x: 20, y: y, width: width, height: height)
        root.addSubview(field)
        return y + height + 4
    }

    @objc func dismiss() { close() }
}

@MainActor
private final class SavePrompt: PasswordBubble, NSTextFieldDelegate {
    let request: PasswordSaveRequest
    private let username = NSTextField()
    private let secure = NSSecureTextField()
    private let plain = NSTextField()
    private let eye = NSButton()
    private static let width: CGFloat = 340

    init(request: PasswordSaveRequest, controller: BrowserWindowController) {
        self.request = request
        super.init(controller: controller, webView: request.webView)
        build()
    }

    private var title: String {
        switch request.mode {
        case .save: "Save password?"
        case .update: "Update password?"
        case .saved: "Password saved"
        }
    }

    private func build() {
        let root = makeRoot(title)
        var y: CGFloat = 50
        let buttons: [PasswordButton]
        if request.mode == .saved {
            y = addText("Your strong password for \(request.origin.display) is saved in Kite. View it in Passwords.", to: root, at: y) + 14
            buttons = [PasswordButton("Manage", primary: false, target: self, action: #selector(manage)),
                       PasswordButton("Done", primary: true, target: self, action: #selector(dismiss))]
        } else {
            y = addField("Username", username, at: y, in: root)
            username.stringValue = request.username
            username.placeholderString = "No username"
            for field in [secure, plain] { field.stringValue = request.password }
            y = addField("Password", secure, at: y, in: root)
            plain.frame = secure.frame
            plain.isHidden = true
            secure.superview?.addSubview(plain)
            eye.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Show password")
            eye.isBordered = false
            eye.contentTintColor = PasswordColors.secondary
            eye.target = self
            eye.action = #selector(toggleReveal)
            eye.frame = NSRect(x: (secure.superview?.bounds.width ?? 0) - 32, y: 4, width: 24, height: 24)
            secure.superview?.addSubview(eye)
            y += 8
            buttons = request.mode == .update
                ? [PasswordButton("Not now", primary: false, target: self, action: #selector(dismiss)),
                   PasswordButton("Update", primary: true, target: self, action: #selector(save))]
                : [PasswordButton("Never", primary: false, target: self, action: #selector(never)),
                   PasswordButton("Save", primary: true, target: self, action: #selector(save))]
        }
        finish(root, buttons: buttons, at: y)
    }

    private func addField(_ title: String, _ field: NSTextField, at y: CGFloat, in root: NSView) -> CGFloat {
        let w = Self.width, pad: CGFloat = 20
        let caption = label(title, size: 11, weight: .medium, color: PasswordColors.secondary)
        caption.frame = NSRect(x: pad, y: y, width: w - pad * 2, height: 14)
        root.addSubview(caption)
        let box = PasswordBox(fill: PasswordColors.field, stroke: PasswordColors.border, radius: 8)
        box.frame = NSRect(x: pad, y: y + 18, width: w - pad * 2, height: 32)
        root.addSubview(box)
        for field in [field] + (field === secure ? [plain] : []) {
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = .systemFont(ofSize: 13)
            field.textColor = PasswordColors.text
            field.delegate = self
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.cell?.usesSingleLineMode = true
        }
        let trailing: CGFloat = field === secure ? 36 : 10
        field.frame = NSRect(x: 10, y: 8, width: box.bounds.width - 10 - trailing, height: 17)
        box.addSubview(field)
        return y + 18 + 32 + 12
    }

    override func show(anchor: NSView?) {
        super.show(anchor: anchor)
        if let delay = PasswordTesting.autoSaveDelay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    PasswordTesting.log("auto-answer: \(self.request.mode)")
                    if self.request.mode == .saved { self.dismiss() } else if LaunchArguments.string("KitePasswordAutoAnswer") == "never" { self.never() } else { self.save() }
                }
            }
        }
    }

    @objc private func toggleReveal() {
        let reveal = plain.isHidden
        if reveal { plain.stringValue = secure.stringValue } else { secure.stringValue = plain.stringValue }
        plain.isHidden = !reveal
        secure.isHidden = reveal
        eye.image = NSImage(systemSymbolName: reveal ? "eye.slash" : "eye", accessibilityDescription: reveal ? "Hide password" : "Show password")
    }

    private var currentPassword: String { plain.isHidden ? secure.stringValue : plain.stringValue }

    @objc func save() {
        let password = currentPassword
        guard !password.isEmpty else { return }
        PasswordManager.shared.accept(request, username: username.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
        close()
    }

    @objc private func never() {
        PasswordManager.shared.neverSave(request)
        close()
    }

    @objc override func dismiss() {
        if request.mode == .saved || request.mode == .update { PasswordManager.shared.finish(request) }
        close()
    }

    @objc private func manage() {
        PasswordManager.shared.finish(request)
        close()
        PasswordManager.shared.openManager()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { save(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        return false
    }
}

// MARK: - Autofill dropdown

private final class DropdownPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class Dropdown {
    let items: [PasswordUI.Suggestion]
    weak var webView: WKWebView?
    weak var controller: BrowserWindowController?
    let frame: PageFrame?
    let onChoose: (PasswordUI.Suggestion) -> Void
    let panel: NSPanel = DropdownPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private var rows: [DropdownRow] = []
    private(set) var highlighted = -1
    private var token: BrowserModel.Token?
    /// When it last appeared or moved (system uptime, as in NSEvent.timestamp).
    private var movedAt: TimeInterval = 0
    private var moveObserver: NSObjectProtocol?

    func accepts(_ time: TimeInterval) -> Bool { time - movedAt >= PasswordUI.earlyInput }

    init(items: [PasswordUI.Suggestion], webView: WKWebView, frame: PageFrame?, controller: BrowserWindowController,
         onChoose: @escaping (PasswordUI.Suggestion) -> Void) {
        self.items = items
        self.frame = frame
        self.webView = webView
        self.controller = controller
        self.onChoose = onChoose
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
    }

    func show(fieldRect css: NSRect, parent: NSWindow) -> Bool {
        guard let webView else { return false }
        // CSS px → web view points: page zoom, plus any obscured inset at the top.
        let zoom = webView.pageZoom
        var rect = NSRect(x: css.minX * zoom, y: css.minY * zoom, width: css.width * zoom, height: css.height * zoom)
        if #available(macOS 26.0, *) {
            rect.origin.x += webView.obscuredContentInsets.left
            rect.origin.y += webView.obscuredContentInsets.top
        }
        if !webView.isFlipped { rect.origin.y = webView.bounds.height - rect.maxY }
        guard webView.bounds.intersects(rect) else { return false }
        let field = parent.convertToScreen(webView.convert(rect, to: nil))

        let width = min(max(field.width, 260), 420)
        let root = PasswordBox(fill: PasswordColors.menu, stroke: PasswordColors.divider, radius: 8)
        var y: CGFloat = 4
        for (index, item) in items.enumerated() {
            if case .manage = item {
                let line = PasswordBox(fill: PasswordColors.divider)
                line.frame = NSRect(x: 0, y: y + 3, width: width, height: 1)
                root.addSubview(line)
                y += 7
            }
            let row = DropdownRow(item: item, width: width) { [weak self] in self?.choose(index) }
            row.accepts = { [weak self] in self?.accepts($0) ?? false }
            row.onHover = { [weak self] in self?.setHighlight(index) }
            row.frame.origin = NSPoint(x: 0, y: y)
            root.addSubview(row)
            rows.append(row)
            y += row.frame.height
        }
        y += 4
        let size = NSSize(width: width, height: y)
        root.frame = NSRect(origin: .zero, size: size)
        panel.setContentSize(size)
        panel.contentView = root
        var origin = NSPoint(x: field.minX, y: field.minY - 2 - y)
        if let screen = parent.screen?.visibleFrame, screen.contains(NSPoint(x: field.midX, y: field.midY)), origin.y < screen.minY {
            origin.y = field.maxY + 2
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        if PasswordManager.shared.testMode {
            PasswordTesting.log("dropdown css=\(css) field=\(field) panel=\(panel.frame) window=\(parent.frame)")
        }
        panel.appearance = parent.effectiveAppearance
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        movedAt = ProcessInfo.processInfo.systemUptime
        moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.movedAt = ProcessInfo.processInfo.systemUptime }
        }
        token = controller?.model.observe { event in
            switch event {
            case .selection, .structure, .tab(_, .url): PasswordUI.hideDropdown()
            default: break
            }
        }
        return true
    }

    func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        setHighlight(highlighted < 0 ? (delta > 0 ? 0 : rows.count - 1) : (highlighted + delta + rows.count) % rows.count)
    }

    private func setHighlight(_ index: Int) {
        highlighted = index
        for (i, row) in rows.enumerated() { row.highlighted = i == index }
    }

    func chooseHighlighted() { if highlighted >= 0 { choose(highlighted) } }

    private func choose(_ index: Int) {
        let item = items[index]
        PasswordUI.hideDropdown()
        onChoose(item)
    }

    func close() {
        if let token { controller?.model.removeObserver(token) }
        token = nil
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        moveObserver = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        // Tell the page script, so its arrow-key handling stops.
        let close = "window.__kitePw && window.__kitePw.close(); window.__kiteAf && window.__kiteAf.close()"
        if let webView, !webView.isChromium {
            webView.evaluateJavaScript(close, in: frame?.webkitFrameInfo, in: PasswordManager.world) { _ in }
        } else if let webView {
            let frame = frame
            Task { @MainActor in _ = try? await webView.kiteCallAsync(close, frame: frame, world: PageWorld(PasswordManager.world)) }
        }
    }
}

private final class DropdownRow: PasswordBox {
    var onHover: (() -> Void)?
    /// Whether a press at this time counts (Dropdown.accepts).
    var accepts: ((TimeInterval) -> Bool)?
    private var pressed = false
    private let action: () -> Void
    var highlighted = false { didSet { fill = highlighted ? PasswordColors.hover : nil } }

    init(item: PasswordUI.Suggestion, width: CGFloat, action: @escaping () -> Void) {
        self.action = action
        super.init(fill: nil)
        let symbol: String, title: String, subtitle: String?
        switch item {
        case .login(let login, let related):
            symbol = "key.fill"
            title = login.username.isEmpty ? "No username" : login.username
            subtitle = related ? login.origin.display : String(repeating: "•", count: 10)
        case .generate(let password):
            symbol = "key.viewfinder"
            title = "Suggest strong password"
            subtitle = password
        case .address(let address):
            symbol = "mappin.and.ellipse"
            title = address.name
            subtitle = address.summary
        case .card(let card, let site):
            symbol = "creditcard"
            title = card.title
            subtitle = [card.expiry.isEmpty ? nil : "Expires \(card.expiry)", site.map { "for \($0)" }].compactMap { $0 }.joined(separator: " · ")
        case .manage(let text):
            symbol = "gearshape"
            title = text
            subtitle = nil
        }
        let height: CGFloat = subtitle == nil ? 32 : 44
        frame = NSRect(x: 0, y: 0, width: width, height: height)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = PasswordColors.secondary
        icon.frame = NSRect(x: 12, y: (height - 16) / 2, width: 16, height: 16)
        addSubview(icon)
        let main = label(title, size: 13, weight: subtitle == nil ? .regular : .medium, color: PasswordColors.text)
        main.frame = NSRect(x: 40, y: subtitle == nil ? 8 : 6, width: width - 52, height: 17)
        addSubview(main)
        if let subtitle {
            let sub = label(subtitle, size: 11, color: PasswordColors.tertiary)
            if case .generate = item { sub.font = .monospacedSystemFont(ofSize: 11, weight: .regular) }
            sub.frame = NSRect(x: 40, y: 24, width: width - 52, height: 14)
            addSubview(sub)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseExited(with event: NSEvent) { highlighted = false }
    override func mouseDown(with event: NSEvent) { pressed = accepts?(event.timestamp) ?? true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if pressed, bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
}
