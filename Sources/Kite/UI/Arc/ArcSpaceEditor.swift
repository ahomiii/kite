import AppKit

/// Popover to create or edit a space: name, color (the fixed `SpaceColor` palette) and icon,
/// plus Arc's Light / Dark / Auto switch. The window shows the color being chosen while the
/// popover is up; Done commits once; Cancel, Esc or a click outside changes nothing.
@MainActor
final class ArcSpaceEditor: NSViewController, NSTextFieldDelegate, NSPopoverDelegate {
    /// Weak: the popover (and its delegate callbacks) can outlive the chrome.
    private weak var chrome: ArcChrome?
    private let space: Space?
    private var iconName: String
    private(set) var color: SpaceColor
    /// The user picked a color here (not only a name or an icon).
    private var choseColor = false
    private let nameField = NSTextField()
    private var iconButtons: [(String, ArcIconButton)] = []
    private var swatches: [ArcSwatchButton] = []
    private var appearanceButtons: [(ArcAppearanceMode, ArcIconButton)] = []
    weak var popover: NSPopover?

    static let icons = ["circle.fill", "star.fill", "heart.fill", "briefcase.fill", "house.fill", "book.fill",
                        "leaf.fill", "flame.fill", "moon.fill", "bolt.fill", "gamecontroller.fill", "cart.fill",
                        "music.note", "airplane", "paintbrush.fill", "graduationcap.fill", "person.fill", "asterisk"]

    init(chrome: ArcChrome, space: Space?) {
        self.chrome = chrome
        self.space = space
        iconName = space?.icon ?? "circle.fill"
        color = space?.color ?? .next(after: chrome.model.spaces)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let width: CGFloat = 300
        let inset: CGFloat = 16
        let content = width - inset * 2
        let root = ArcFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        var y: CGFloat = 16

        let title = NSTextField(labelWithString: space == nil ? "New Space" : "Edit Space")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: inset, y: y + 2, width: 140, height: 17)
        root.addSubview(title)
        // Light / Dark / Auto (per app, like Arc).
        let modes: [(ArcAppearanceMode, String, String)] = [(.light, "sun.max.fill", "Light"), (.dark, "moon.fill", "Dark"),
                                                            (.auto, "circle.lefthalf.filled", "Automatic")]
        for (index, (mode, symbol, tip)) in modes.enumerated() {
            let button = ArcIconButton(symbol: symbol, size: 12, weight: .medium)
            button.toolTip = tip
            button.frame = NSRect(x: width - inset - CGFloat(3 - index) * 28, y: y - 2, width: 26, height: 24)
            button.onClick = { [unowned self] in
                ArcAppearanceMode.current = mode
                self.refresh()
                DispatchQueue.main.async { [weak self] in self?.refresh() }   // once the popover took the new look
            }
            root.addSubview(button)
            appearanceButtons.append((mode, button))
        }
        y += 28

        nameField.placeholderString = "Space name"
        nameField.stringValue = space?.name ?? ""
        nameField.font = .systemFont(ofSize: 13)
        nameField.bezelStyle = .roundedBezel
        nameField.delegate = self
        nameField.frame = NSRect(x: inset, y: y, width: content, height: 24)
        root.addSubview(nameField)
        y += 36

        y = addSectionLabel("Color", to: root, y: y, width: width)
        let pitch = content / CGFloat(SpaceColor.allCases.count)
        for (index, option) in SpaceColor.allCases.enumerated() {
            let swatch = ArcSwatchButton(color: option)
            swatch.toolTip = option.title
            swatch.frame = NSRect(x: inset + CGFloat(index) * pitch + (pitch - 28) / 2, y: y, width: 28, height: 28)
            swatch.onClick = { [unowned self] in self.choose(option) }
            root.addSubview(swatch)
            swatches.append(swatch)
        }
        y += 28 + 16

        y = addSectionLabel("Icon", to: root, y: y, width: width)
        let columns = 9
        let cell: CGFloat = content / CGFloat(columns)
        for (index, name) in Self.icons.enumerated() {
            let isDot = name == "circle.fill"
            let button = ArcIconButton(symbol: name, size: isDot ? 7 : 13, weight: .medium)
            button.frame = NSRect(x: inset + CGFloat(index % columns) * cell, y: y + CGFloat(index / columns) * cell,
                                  width: cell - 2, height: cell - 2)
            button.onClick = { [unowned self] in self.iconName = name; self.refresh() }
            root.addSubview(button)
            iconButtons.append((name, button))
        }
        y += CGFloat((Self.icons.count + columns - 1) / columns) * cell + 14

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let done = NSButton(title: space == nil ? "Create Space" : "Done", target: self, action: #selector(done(_:)))
        done.keyEquivalent = "\r"
        done.bezelColor = NSColor(arcHex: 0x3139FB)
        done.sizeToFit()
        cancel.sizeToFit()
        done.frame = NSRect(x: width - inset - done.frame.width, y: y, width: done.frame.width, height: done.frame.height)
        cancel.frame = NSRect(x: done.frame.minX - 8 - cancel.frame.width, y: y, width: cancel.frame.width,
                              height: cancel.frame.height)
        root.addSubview(cancel)
        root.addSubview(done)
        y += done.frame.height + 16
        root.frame.size.height = y
        view = root
        preferredContentSize = root.frame.size
        refresh()
    }

    private func addSectionLabel(_ text: String, to root: NSView, y: CGFloat, width: CGFloat) -> CGFloat {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.frame = NSRect(x: 16, y: y, width: 120, height: 15)
        root.addSubview(label)
        return y + 22
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
        showPreview()
    }

    /// Picks a color: the swatch, the icons and (for the space in front or a new one) the window show it at once.
    func choose(_ option: SpaceColor) {
        color = option
        choseColor = true
        refresh()
        showPreview()
    }

    /// The window wears the color while it is chosen: for the space in front, or a new one (it comes to the front).
    private func showPreview() {
        guard let chrome, space == nil || space === chrome.model.currentSpace else { return }
        chrome.previewSpaceColor(color)
    }

    private func refresh() {
        // Resolved for the popover's own look (a layer's color doesn't follow it by itself).
        let dark = view.effectiveAppearance.arcIsDark
        let ink = color.ink(dark: dark)
        let label = NSColor(white: dark ? 1 : 0, alpha: 1)
        for (name, button) in iconButtons {
            let selected = name == iconName
            button.tintColor = selected ? ink : label.withAlphaComponent(dark ? 0.72 : 0.62)
            button.hoverTintColor = selected ? nil : label.withAlphaComponent(dark ? 0.95 : 0.85)
            button.hoverColor = label.withAlphaComponent(dark ? 0.10 : 0.06)
            button.layer?.borderWidth = selected ? 1.5 : 0
            button.layer?.borderColor = ink.cgColor
            button.layer?.cornerRadius = 6
            button.needsDisplay = true
        }
        for swatch in swatches { swatch.isChosen = swatch.color == color }
        let mode = ArcAppearanceMode.current
        for (option, button) in appearanceButtons {
            button.tintColor = option == mode ? NSColor(arcHex: 0x458AFF) : label.withAlphaComponent(dark ? 0.62 : 0.55)
            button.hoverTintColor = option == mode ? nil : label.withAlphaComponent(dark ? 0.9 : 0.8)
            button.hoverColor = label.withAlphaComponent(dark ? 0.10 : 0.06)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        refresh()   // the ring follows light / dark
    }

    @objc private func cancel(_ sender: Any?) { popover?.performClose(nil) }

    /// The one model change (and session save) of an edit.
    @objc private func done(_ sender: Any?) {
        guard let chrome else { popover?.performClose(nil); return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let space {
            if !name.isEmpty { space.name = name }
            space.icon = iconName
            space.color = color
            chrome.model.updateSpace(space)
        } else {
            chrome.model.addSpace(name: name.isEmpty ? "Space \(chrome.model.spaces.count + 1)" : name, icon: iconName, color: color)
        }
        if choseColor { chrome.showSpaceColors() }
        popover?.performClose(nil)
    }

    // MARK: NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) { chrome?.previewSpaceColor(nil) }

    // MARK: Self-test

    func testDone() { done(nil) }
    var testSwatches: [ArcSwatchButton] { swatches }
}

/// One color of the space palette: a filled circle, ringed in its own ink when chosen.
/// Hover lifts the ring in faintly (brighter, never darker).
final class ArcSwatchButton: ArcHoverView {
    let color: SpaceColor
    var onClick: (() -> Void)?
    var isChosen = false { didSet { if isChosen != oldValue { needsDisplay = true } } }
    private let dot = CALayer()
    private let ring = CAShapeLayer()

    init(color: SpaceColor) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        ring.fillColor = nil
        ring.lineWidth = 2
        layer?.addSublayer(ring)
        layer?.addSublayer(dot)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(color.title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.arcWithoutAnimation {
            let d: CGFloat = 20
            dot.frame = CGRect(x: (bounds.width - d) / 2, y: (bounds.height - d) / 2, width: d, height: d)
            dot.cornerRadius = d / 2
            ring.frame = bounds
            ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
        }
    }

    override func updateLayer() {
        let ink = color.ink(dark: effectiveAppearance.arcIsDark)
        CATransaction.arcWithoutAnimation {
            dot.backgroundColor = ink.cgColor
            ring.strokeColor = ink.cgColor
            ring.opacity = isChosen ? 1 : isHovered ? 0.35 : 0
        }
        setAccessibilityValue(isChosen)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
