import AppKit

/// The sidebar "URL bar": a rounded well showing the domain only (or a search
/// glass and "Search or Enter URL..." with no page), copy link and site controls
/// on the right while hovered, and a thin load-progress bar. Clicking it opens
/// the command bar on the current tab (Arc's ⌘L).
final class ArcAddressPill: ArcHoverView {
    unowned let chrome: ArcChrome
    private let label = NSTextField(labelWithString: "")
    private let lock = ArcIconLayer()
    private let searchGlass = ArcIconLayer()
    private var hasPage = false
    private var displayedURL: URL?
    private let copyButton = ArcIconButton(symbol: "link", size: 13, weight: .medium)
    private let controlsButton = ArcIconButton(symbol: "slider.horizontal.3", size: 13, weight: .medium)
    private let progressLayer = CALayer()
    private var showsLock = false
    private var progressVisible = false

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        layer?.addSublayer(searchGlass)
        searchGlass.setSymbol("magnifyingglass", size: 11, weight: .medium, scale: 2)
        layer?.addSublayer(lock)
        lock.isHidden = true
        lock.setSymbol("lock.open.fill", size: 11, weight: .semibold, scale: 2)
        layer?.masksToBounds = true
        progressLayer.anchorPoint = .zero
        progressLayer.opacity = 0
        progressLayer.actions = ["position": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(progressLayer)
        for button in [copyButton, controlsButton] {
            button.cornerRadius = 6
            button.tintColor = ArcColor.pillText
            addSubview(button)
        }
        copyButton.toolTip = "Copy URL"
        copyButton.onClick = { [unowned self] in self.chrome.copyURL() }
        controlsButton.toolTip = "Site Controls"
        controlsButton.onClick = { [unowned self] in
            let menu = self.chrome.siteControlsMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: self.controlsButton.frame.minX, y: self.bounds.maxY + 4), in: self)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        lock.setSymbol("lock.open.fill", size: 11, weight: .semibold, scale: window?.backingScaleFactor ?? 2)
        searchGlass.setSymbol("magnifyingglass", size: 11, weight: .medium, scale: window?.backingScaleFactor ?? 2)
    }

    override func hoverChanged() { updateButtons() }

    var testButtonsVisible: Bool { !copyButton.isHidden && !controlsButton.isHidden }

    /// Copy link and site controls show while the pointer is on the pill (Arc).
    private func updateButtons() {
        let show = hasPage && isHovered
        copyButton.isHidden = !show
        controlsButton.isHidden = !show
        needsLayout = true
    }

    func update() {
        let tab = chrome.model.selectedTab
        let url = tab?.displayURL
        displayedURL = url
        hasPage = url != nil
        updateLabelText()
        searchGlass.isHidden = hasPage
        toolTip = url.map(URLDisplay.editString)
        let insecure = tab?.security == .insecure || tab?.security == .mixedContent
        if insecure != showsLock { showsLock = insecure; lock.isHidden = !insecure }
        updateButtons()
        needsDisplay = true
        updateProgress(animated: false)
    }

    private func updateLabelText() {
        guard let url = displayedURL else {
            label.stringValue = "Search or Enter URL..."
            return
        }
        let scheme = url.scheme?.lowercased()
        let available = label.frame.width
        if (scheme == "http" || scheme == "https"), available > 0, let font = label.font {
            label.stringValue = URLDisplay.elidedHost(of: url, font: font, width: available)
        } else {
            label.stringValue = url.arcDisplayHost
        }
    }

    func tabChanged(_ field: Tab.Field) {
        switch field {
        case .url, .title, .security: update()
        case .progress, .loading: updateProgress(animated: true)
        default: break
        }
    }

    private func updateProgress(animated: Bool) {
        let tab = chrome.model.selectedTab
        let width = bounds.width
        let loading = tab?.isLoading ?? false
        if loading {
            let fraction = max(0.08, min(1, tab?.progress ?? 0))
            CATransaction.begin()
            CATransaction.setDisableActions(!animated || !progressVisible)
            CATransaction.setAnimationDuration(0.25)
            progressLayer.bounds = CGRect(x: 0, y: 0, width: width * fraction, height: 2)
            progressLayer.opacity = 1
            CATransaction.commit()
            progressVisible = true
        } else if progressVisible {
            progressVisible = false
            guard animated else { progressLayer.opacity = 0; return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            progressLayer.bounds = CGRect(x: 0, y: 0, width: width, height: 2)
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.progressVisible else { return }
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.3)
                    self.progressLayer.opacity = 0
                    CATransaction.commit()
                }
            }
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x: CGFloat = 11
        CATransaction.arcWithoutAnimation {
            lock.frame = CGRect(x: 10, y: (h - 14) / 2, width: 12, height: 14)
            searchGlass.frame = CGRect(x: 8.5, y: (h - 18) / 2, width: 18, height: 18)
            // Bottom edge of the pill (the layer is flipped with the view).
            progressLayer.position = CGPoint(x: 0, y: isFlippedLayer ? h - 2 : 0)
        }
        if showsLock { x = 26 }
        if !hasPage { x = 32 }
        let buttonSize: CGFloat = 26
        controlsButton.frame = NSRect(x: bounds.width - 6 - buttonSize, y: (h - buttonSize) / 2, width: buttonSize, height: buttonSize)
        copyButton.frame = controlsButton.frame.offsetBy(dx: -(buttonSize + 2), dy: 0)
        let trailing = copyButton.isHidden ? bounds.width - 10 : copyButton.frame.minX - 4
        let labelHeight: CGFloat = 17
        label.frame = NSRect(x: x, y: (h - labelHeight) / 2 + 0.5, width: max(0, trailing - x), height: labelHeight)
        updateLabelText()
        updateProgress(animated: false)
    }

    private var isFlippedLayer: Bool { layer?.isGeometryFlipped ?? false }

    override func updateLayer() {
        layer?.cornerRadius = ArcMetrics.itemRadius
        layer?.cornerCurve = .continuous
        let isPrivate = chrome.model.isPrivate
        let hovered = isPressed || isHovered
        layer?.backgroundColor = (isPrivate ? (hovered ? ArcColor.privatePillHovered : ArcColor.privatePill)
            : hovered ? ArcColor.pillHovered : ArcColor.pillFill).cgColor
        label.textColor = ArcColor.pillText
        searchGlass.tint = ArcColor.pillText.cgColor
        lock.tint = ArcColor.insecure.cgColor
        progressLayer.backgroundColor = ArcColor.loading.cgColor
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { chrome.showCommandBar(.currentTab) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard chrome.model.selectedTab?.url != nil else { return nil }
        let menu = NSMenu()
        let copy = NSMenuItem(title: "Copy URL", action: #selector(copy(_:)), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        return menu
    }

    @objc private func copy(_ sender: Any?) { chrome.copyURL() }
}
