import AppKit

/// Bottom of the sidebar: Downloads on the left, the space switcher
/// in the middle (each space's icon in its color; scrolling over it switches,
/// wrapping around), "+" on the right. Dropping a tab on a space icon moves it
/// to that space.
final class ArcBottomBar: ArcFlippedView {
    unowned let chrome: ArcChrome
    private let library = ArcIconButton(symbol: ArcBottomBar.librarySymbol, size: 16)
    private let plus = ArcIconButton(symbol: "plus", size: 17)
    /// Arc's Library glyph is a filled archive box.
    static let librarySymbol = "archivebox.fill"
    private var spaceButtons: [ArcIconButton] = []
    private var spaceIDs: [UUID] = []

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        wantsLayer = true
        library.toolTip = "Library"
        library.onClick = { [unowned self] in self.popUp(self.chrome.downloadsMenu(), from: self.library) }
        plus.toolTip = "New…"
        plus.onClick = { [unowned self] in self.popUp(self.chrome.plusMenu(), from: self.plus) }
        if chrome.model.isPrivate { plus.tintColor = ArcColor.privateNavIcon }
        addSubview(library)
        addSubview(plus)
        registerForDraggedTypes([.arcTab, .arcSplit])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func popUp(_ menu: NSMenu, from button: NSView) {
        menu.popUp(positioning: nil, at: NSPoint(x: button.frame.minX, y: button.frame.minY - 4), in: self)
    }

    var plusButton: NSView { plus }

    /// The icon of `space`.
    func button(for space: Space) -> NSView? { spaceIDs.firstIndex(of: space.id).flatMap { spaceButtons.indices.contains($0) ? spaceButtons[$0] : nil } }

    func reload() {
        let spaces = chrome.model.spaces
        spaceButtons.forEach { $0.removeFromSuperview() }
        spaceButtons = []
        spaceIDs = spaces.map(\.id)
        // The only space too: its icon is where its name, color and icon are changed. A private window has nothing to change.
        if spaces.count > 1 || !chrome.model.isPrivate {
            for (index, space) in spaces.enumerated() {
                let icon = space.icon.isEmpty ? "circle.fill" : space.icon
                let isDot = icon == "circle.fill"
                let button = ArcIconButton(symbol: icon, size: isDot ? 6 : 13, weight: isDot ? .regular : .semibold)
                button.toolTip = space.name
                button.hoverColor = nil
                button.pressedColor = nil
                button.onClick = { [unowned self] in
                    if self.chrome.model.spaces.count > 1 { self.chrome.model.selectSpace(at: index) }
                    else { self.chrome.showSpaceEditor(for: space) }
                }
                button.menuProvider = { [unowned self] in self.chrome.spaceMenu(for: space) }
                addSubview(button)
                spaceButtons.append(button)
            }
        }
        updateSelection()
        updateDownloads()
        needsLayout = true
    }

    func updateSelection() {
        let spaces = chrome.model.spaces
        let current = chrome.model.currentSpaceIndex
        let currentID = chrome.sidebarDisplayedSpaceID ?? chrome.model.currentSpace.id
        for (index, button) in spaceButtons.enumerated() {
            let selected = spaceIDs.indices.contains(index) ? spaceIDs[index] == currentID : index == current
            var color = spaces.first { spaceIDs.indices.contains(index) && $0.id == spaceIDs[index] }?.color ?? .gray
            if selected, let preview = chrome.previewColor { color = preview }
            if chrome.model.isPrivate || spaces.allSatisfy(\.color.isNeutral) {
                button.tintColor = selected ? ArcColor.navIcon : ArcColor.navIconDisabled
                button.hoverTintColor = selected ? nil : ArcColor.navIcon
            } else {
                // The others quieter, in their own color; brighter under the pointer.
                button.tintColor = selected ? (color.isNeutral ? ArcColor.navIcon : color.ink) : color.ink(alpha: (0.5, 0.62))
                button.hoverTintColor = selected ? nil : color.ink
            }
        }
    }

    /// The icon colors as drawn (self-test).
    var testSpaceTints: [NSColor] { spaceButtons.map(\.tintColor) }

    // MARK: Scroll to switch

    private var scrollAmount: CGFloat = 0
    private var scrolledThisGesture = false

    /// Scrolling up or down over the bar goes to the previous or next space, wrapping around
    /// (Zen): one space per wheel notch, one per trackpad gesture. Sideways swipes stay the
    /// sidebar's swipe between spaces.
    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY, dx = event.scrollingDeltaX
        guard chrome.model.spaces.count > 1, abs(dy) > abs(dx), event.momentumPhase == [] else {
            if abs(dx) >= abs(dy) { super.scrollWheel(with: event) }
            return
        }
        if !event.hasPreciseScrollingDeltas {
            switchSpace(by: dy > 0 ? -1 : 1)
            return
        }
        if event.phase == .began || event.phase == .mayBegin { scrollAmount = 0; scrolledThisGesture = false }
        scrollAmount += dy
        if !scrolledThisGesture, abs(scrollAmount) > 18 {
            scrolledThisGesture = true
            switchSpace(by: scrollAmount > 0 ? -1 : 1)
        }
    }

    /// The space `step` places away from the current one, wrapping around.
    func switchSpace(by step: Int) {
        let count = chrome.model.spaces.count
        guard count > 1 else { return }
        chrome.model.selectSpace(at: ((chrome.model.currentSpaceIndex + step) % count + count) % count)
    }

    func updateDownloads() {
        let active = DownloadManager.shared.items(visibleIn: chrome.model).contains { !$0.finished && !$0.failed }
        library.setSymbol(active ? "arrow.down.circle" : Self.librarySymbol, size: 16)
        library.tintColor = active ? ArcColor.loading : chrome.model.isPrivate ? ArcColor.privateNavIcon : ArcColor.navIcon
    }

    override func layout() {
        super.layout()
        let h = bounds.height, size: CGFloat = 28
        library.frame = NSRect(x: 10, y: (h - size) / 2, width: size, height: size)
        plus.frame = NSRect(x: bounds.width - 10 - size, y: (h - size) / 2, width: size, height: size)
        guard !spaceButtons.isEmpty else { return }
        let allDots = chrome.model.spaces.allSatisfy { $0.icon.isEmpty || $0.icon == "circle.fill" }
        let pitch: CGFloat = allDots ? 14 : 26
        let available = plus.frame.minX - library.frame.maxX - 8
        let step = min(pitch, available / CGFloat(spaceButtons.count))
        let total = step * CGFloat(spaceButtons.count)
        var x = round((bounds.width - total) / 2)
        for button in spaceButtons {
            button.frame = NSRect(x: x, y: (h - 24) / 2, width: step, height: 24)
            x += step
        }
    }

    override func mouseDown(with event: NSEvent) { arcDragWindow(with: event) }

    // MARK: Drop a tab on a space

    /// The space whose icon is under `point` (this view's coordinates).
    func spaceIndex(at point: NSPoint) -> Int? {
        guard bounds.contains(point), spaceButtons.count > 1 else { return nil }
        return spaceButtons.firstIndex { NSRect(x: $0.frame.minX, y: 0, width: $0.frame.width, height: bounds.height).contains(point) }
    }

    /// Centre of a space icon in this view's coordinates (self-test).
    func testCenterOfSpace(_ index: Int) -> NSPoint {
        guard spaceButtons.indices.contains(index) else { return .zero }
        return NSPoint(x: spaceButtons[index].frame.midX, y: spaceButtons[index].frame.midY)
    }

    private var dropIndex: Int? {
        didSet {
            guard dropIndex != oldValue else { return }
            for (index, button) in spaceButtons.enumerated() { button.isDropTarget = index == dropIndex }
            if dropIndex != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        }
    }

    private func draggedTab(_ info: NSDraggingInfo) -> Tab? {
        guard let text = info.draggingPasteboard.string(forType: .arcTab), let id = UUID(uuidString: text) else { return nil }
        return chrome.model.tab(id: id)
    }

    /// Moves `tab` to the space under `point`; the drag delegate and the self-test use it.
    @discardableResult
    func performDrop(tab: Tab, at point: NSPoint) -> Bool {
        dropIndex = nil
        guard let index = spaceIndex(at: point) else { return false }
        return chrome.moveTab(tab, toSpaceAt: index)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    /// A split dragged by its sidebar row.
    private func draggedSplit(_ info: NSDraggingInfo) -> SplitGroup? {
        guard let text = info.draggingPasteboard.string(forType: .arcSplit), let id = UUID(uuidString: text) else { return nil }
        return chrome.splitGroup(id: id)
    }

    /// Moves a split's panes together to the space under `point` (the drag delegate, self-tests).
    @discardableResult
    func performDrop(split: SplitGroup, at point: NSPoint) -> Bool {
        dropIndex = nil
        guard let index = spaceIndex(at: point) else { return false }
        return chrome.moveSplit(split, toSpaceAt: index)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let carries = draggedTab(sender) != nil || draggedSplit(sender) != nil
        let index = !carries ? nil : spaceIndex(at: convert(sender.draggingLocation, from: nil))
        dropIndex = index
        return index == nil ? [] : .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropIndex = nil }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let split = draggedSplit(sender) { return performDrop(split: split, at: convert(sender.draggingLocation, from: nil)) }
        guard let tab = draggedTab(sender) else { dropIndex = nil; return false }
        return performDrop(tab: tab, at: convert(sender.draggingLocation, from: nil))
    }
}

// MARK: - Downloads

/// Arc's download progress card above the bottom bar (most recent active
/// download; stays visible briefly after completion so fast downloads show
/// clear feedback and one-click Show in Finder).
final class ArcDownloadCard: ArcHoverView {
    unowned let chrome: ArcChrome
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let progressBar = DownloadProgressBar()
    private let cancel = ArcIconButton(symbol: "xmark", size: 10, weight: .bold)
    private var monitorListener: UUID?
    private weak var item: DownloadManager.Item?
    private var dismissed = Set<ObjectIdentifier>()
    private var hideTimer: Timer?
    var onVisibilityChanged: (() -> Void)?
    let preferredHeight: CGFloat = 52
    private static let completedDisplaySeconds: TimeInterval = 8

    init(chrome: ArcChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        name.font = .systemFont(ofSize: 12, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11)
        detail.lineBreakMode = .byTruncatingTail
        addSubview(name)
        addSubview(detail)
        addSubview(progressBar)
        cancel.tintColor = ArcColor.muted
        cancel.toolTip = "Cancel Download"
        cancel.onClick = { [weak self] in
            guard let self, let item = self.item else { return }
            if item.finished || item.failed {
                self.dismiss(item)
            } else {
                DownloadManager.shared.cancel(item)
            }
        }
        addSubview(cancel)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        hideTimer?.invalidate()
        if let id = monitorListener {
            MainActor.assumeIsolated { DownloadProgressMonitor.shared.removeListener(id) }
        }
    }

    private func dismiss(_ target: DownloadManager.Item) {
        dismissed.insert(ObjectIdentifier(target))
        hideTimer?.invalidate()
        hideTimer = nil
        let wasHidden = isHidden
        reload()
        if wasHidden != isHidden { onVisibilityChanged?() }
    }

    func reload() {
        hideTimer?.invalidate()
        hideTimer = nil
        let visible = DownloadManager.shared.items(visibleIn: chrome.model)
        let active = visible.first { !$0.finished && !$0.failed }
        let now = Date()
        let recent = active ?? visible.first {
            ($0.finished || $0.failed) && !dismissed.contains(ObjectIdentifier($0))
                && ($0.completedAt.map { now.timeIntervalSince($0) < Self.completedDisplaySeconds } ?? false)
        }
        isHidden = recent == nil
        guard let shown = recent else {
            if let id = monitorListener {
                DownloadProgressMonitor.shared.removeListener(id)
                monitorListener = nil
            }
            item = nil
            return
        }
        item = shown
        if shown.finished || shown.failed {
            if let id = monitorListener {
                DownloadProgressMonitor.shared.removeListener(id)
                monitorListener = nil
            }
            let elapsed = shown.completedAt.map { now.timeIntervalSince($0) } ?? 0
            let remaining = max(0.5, Self.completedDisplaySeconds - elapsed)
            hideTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self, weak shown] _ in
                MainActor.assumeIsolated {
                    guard let self, let shown else { return }
                    self.dismiss(shown)
                }
            }
        } else if monitorListener == nil {
            monitorListener = DownloadProgressMonitor.shared.addListener { [weak self] in self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        guard let item else { return }
        if item.finished {
            name.stringValue = item.filename.isEmpty ? "Download complete" : item.filename
            detail.stringValue = "Downloaded — Click to show in Finder"
            cancel.toolTip = "Dismiss"
            progressBar.isHidden = false
            progressBar.display(item)
        } else if item.failed {
            name.stringValue = item.filename.isEmpty ? "Download failed" : item.filename
            detail.stringValue = item.failureMessage ?? "Failed"
            cancel.toolTip = "Dismiss"
            progressBar.isHidden = true
        } else {
            let more = DownloadManager.shared.items(visibleIn: chrome.model).filter { !$0.finished && !$0.failed }.count - 1
            name.stringValue = (item.filename.isEmpty ? "Downloading…" : item.filename) + (more > 0 ? "  +\(more)" : "")
            detail.stringValue = DownloadText.status(item)
            cancel.toolTip = "Cancel Download"
            progressBar.isHidden = false
            progressBar.display(item)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        name.frame = NSRect(x: 10, y: 8, width: w - 44, height: 16)
        cancel.frame = NSRect(x: w - 30, y: 6, width: 22, height: 22)
        progressBar.frame = NSRect(x: 10, y: 25, width: max(0, w - 20), height: 8)
        detail.frame = NSRect(x: 10, y: 33, width: w - 20, height: 14)
    }

    override func updateLayer() {
        layer?.cornerRadius = ArcMetrics.itemRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (isHovered ? ArcColor.itemHovered : ArcColor.itemBackground).cgColor
        name.textColor = ArcColor.titleSelected
        detail.textColor = ArcColor.muted
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        guard bounds.contains(convert(event.locationInWindow, from: nil)),
              let item, item.destination != nil else { return }
        DownloadManager.shared.reveal(item)
        if item.finished { dismiss(item) }
    }
}

/// Small transient notice ("Copied URL") above the bottom bar, optionally with one
/// action ("Deleted “Work”" with Undo), which keeps it up a little longer.
final class ArcToast: ArcFlippedView {
    private let label = NSTextField(labelWithString: "")
    private let button = ArcToastButton()
    private var generation = 0
    private var action: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        button.isHidden = true
        button.onClick = { [weak self] in
            guard let self, let action = self.action else { return }
            self.action = nil
            self.hide(after: 0)
            action()
        }
        addSubview(button)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard action != nil, !isHidden else { return nil }
        return button.frame.contains(convert(point, from: superview)) ? button : nil
    }

    override var fittingSize: NSSize { NSSize(width: 100, height: 30) }

    var actionTitle: String? { action == nil ? nil : button.title }
    func pressAction() { button.testPress() }

    func show(_ text: String, action: (title: String, perform: () -> Void)? = nil) {
        label.stringValue = text
        label.alignment = action == nil ? .center : .left
        self.action = action?.perform
        button.title = action?.title ?? ""
        button.isHidden = action == nil
        needsLayout = true
        generation += 1
        isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            animator().alphaValue = 1
        }
        hide(after: action == nil ? 1.6 : 5)
    }

    private func hide(after delay: TimeInterval) {
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == current else { return }
            self.action = nil
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                self.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated { if self.generation == current { self.isHidden = true } }
            })
        }
    }

    override func layout() {
        super.layout()
        let buttonWidth: CGFloat = button.isHidden ? 0 : button.preferredWidth
        button.frame = NSRect(x: bounds.width - 4 - buttonWidth, y: 3, width: buttonWidth, height: bounds.height - 6)
        let trailing = button.isHidden ? 8 : bounds.width - button.frame.minX + 6
        label.frame = NSRect(x: button.isHidden ? 8 : 12, y: (bounds.height - 16) / 2,
                             width: max(0, bounds.width - (button.isHidden ? 8 : 12) - trailing), height: 16)
    }

    override func updateLayer() {
        layer?.cornerRadius = ArcMetrics.itemRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ArcColor.tabCurrent.cgColor
        label.textColor = ArcColor.titleSelected
        layer?.shadowColor = ArcColor.tabShadow.cgColor
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 2
        layer?.shadowOffset = CGSize(width: 0, height: 1)
    }
}

/// The toast's one action: a small ghost button that lights up on hover.
final class ArcToastButton: ArcHoverView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue; needsLayout = true }
    }
    var preferredWidth: CGFloat { ceil(label.attributedStringValue.size().width) + 20 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 0, y: (bounds.height - 16) / 2, width: bounds.width, height: 16)
        setAccessibilityLabel(label.stringValue)
    }

    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (isPressed ? ArcColor.itemPressed : isHovered ? ArcColor.itemHovered : ArcColor.itemBackground).cgColor
        label.textColor = ArcColor.titleSelected
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    /// Self-test: what a click does.
    func testPress() { onClick?() }
}
