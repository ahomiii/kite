import AppKit

extension NSPasteboard.PasteboardType {
    /// A tab dragged inside Kite's Arc sidebar (value: the tab's UUID).
    static let arcTab = NSPasteboard.PasteboardType("local.kite.arc.tab")
}

/// Extra highlight of a sidebar row (Arc's TabCellBackground… tokens).
enum ArcRowState {
    case normal
    /// On screen beside the current tab (split view).
    case visible
    /// ⌘-clicked.
    case multiSelected
}

/// Shared behavior of sidebar tab rows and favorite tiles: favicon, selection,
/// sleeping (unloaded) state, click/select, middle-click close, context menu
/// and dragging.
class ArcTabItemView: ArcHoverView, NSDraggingSource {
    let tab: Tab
    unowned let chrome: ArcChrome
    let icon = ArcIconLayer()
    private(set) var isCurrent = false
    private(set) var rowState: ArcRowState = .normal
    private var mouseDownEvent: NSEvent?
    private var didSelectOnMouseDown = false

    init(tab: Tab, chrome: ArcChrome) {
        self.tab = tab
        self.chrome = chrome
        super.init(frame: .zero)
        layer?.addSublayer(icon)
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    var isSleeping: Bool { !tab.isLive && !isCurrent }

    override func hoverChanged() {
        super.hoverChanged()
        if isHovered {
            Preconnect.hoverTab(tab, in: chrome.controller.model)
            HoverCard.shared.show(tab, anchor: self, delay: hoverCardDelay, placement: .beside)
        } else {
            Preconnect.endTabHover(tab)
            HoverCard.shared.end(tab)
        }
    }

    /// How long the pointer rests before the hover card (title, host, memory) shows: a row
    /// already shows its title, a tile only its icon.
    var hoverCardDelay: TimeInterval { 0.8 }

    var movedAway: Bool {
        guard tab.kind != .normal, let home = tab.homeURL, let url = tab.url else { return false }
        return !url.arcSamePage(as: home)
    }

    func setCurrent(_ current: Bool) {
        guard current != isCurrent else { return }
        isCurrent = current
        currentChanged()
        needsDisplay = true
    }

    func currentChanged() {}

    func refreshState(_ highlights: ArcRowHighlights) {
        let state = highlights.state(of: tab)
        guard state != rowState else { return }
        rowState = state
        needsDisplay = true
    }

    /// Updates what `field` affects; nil = everything.
    func update(_ field: Tab.Field?) {
        if field == nil || field == .favicon || field == .url { updateIcon() }
    }

    func updateIcon() {
        let scale = window?.backingScaleFactor ?? 2
        if let image = tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url ?? tab.homeURL) {
            icon.setImage(image)
        } else {
            icon.setSymbol(tab.url == nil && tab.homeURL == nil ? "plus.square.dashed" : "globe",
                           size: 13, weight: .regular, scale: scale)
            needsDisplay = true
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if icon.symbolName != nil { updateIcon() }
    }

    override func updateLayer() {
        icon.tint = ArcColor.muted.cgColor
        icon.opacity = isSleeping ? 0.55 : 1
    }

    // MARK: Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        HoverCard.shared.hide()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        if event.modifierFlags.contains(.command) { chrome.toggleMultiSelect(tab); return }
        mouseDownEvent = event
        setPressed(true)
        didSelectOnMouseDown = false
        chrome.tabBeforePress = nil
        if !clickHitsAccessory(event) && !isCurrent {
            // Arc selects on mouse down: switching feels instant.
            didSelectOnMouseDown = true
            chrome.tabBeforePress = chrome.model.selectedTab
            chrome.select(tab)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent else { return }
        let a = start.locationInWindow, b = event.locationInWindow
        guard hypot(a.x - b.x, a.y - b.y) > 4 else { return }
        mouseDownEvent = nil
        setPressed(false)
        beginDrag(with: start)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownEvent != nil else { return }
        mouseDownEvent = nil
        setPressed(false)
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if clickHitsAccessory(event) {
            accessoryClicked(event)
        } else if !didSelectOnMouseDown {
            clicked()
        }
    }

    /// Click on an already selected item.
    func clicked() { chrome.select(tab) }

    /// Whether a click lands on the favicon-reset hot spot and similar.
    func clickHitsAccessory(_ event: NSEvent) -> Bool { false }
    func accessoryClicked(_ event: NSEvent) {}

    override func otherMouseUp(with event: NSEvent) {
        HoverCard.shared.hide()
        if event.buttonNumber == 2 { chrome.close(tab) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        HoverCard.shared.hide()
        return chrome.contextMenu(for: tab)
    }

    // MARK: Drag source

    private func beginDrag(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(tab.id.uuidString, forType: .arcTab)
        if let url = tab.url ?? tab.homeURL {
            item.setString(url.absoluteString, forType: .URL)
            item.setString(url.absoluteString, forType: .string)
        }
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(bounds, contents: snapshot())
        chrome.dragBegan(tab)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    private func snapshot() -> NSImage {
        let wasHovered = isHovered
        setHovered(false)
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            image.addRepresentation(rep)
        }
        setHovered(wasHovered)
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Outside Kite nothing takes the tab: released there it opens in a new window (Chromium).
        context == .withinApplication ? [.move, .copy] : []
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        // Out of every window the tab becomes a window where it is dropped: no slide back.
        session.animatesToStartingPositionsOnCancelOrFail = TabDragSession.isOverBrowserWindow(screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        chrome.dragEnded()
        if operation == [] { TabDragSession.dropOutsideWindows(tab, from: chrome.controller, at: screenPoint) }
    }
}

// MARK: - Tab row

/// One row of the Pinned or Today list (36 pt tall on a 41 pt pitch; the
/// selected tab is an elevated white pill).
final class ArcTabRowView: ArcTabItemView {
    // Few tabs need these two: they are made the first time they show, so a long
    // list builds faster.
    private var slash: NSTextField?
    private var audio: ArcIconButton?
    private lazy var title = makeTitle()
    private lazy var closeButton = makeCloseButton()
    /// Within a page of the visible part of the list (ArcSpaceView). A row scrolled further away
    /// keeps only its place: its title, icon and buttons leave the view tree, and with hundreds of
    /// tabs a space switch no longer moves, lays out and draws all of them.
    private(set) var isNear = false
    private var showsSlash = false
    private var showsAudio = false
    /// Title ink of private windows (nil: the neutral tokens).
    var titleInk: NSColor? { didSet { if titleInk != oldValue, isNear { updateTitleStyle() } } }

    func setNear(_ near: Bool) {
        guard near != isNear else { return }
        isNear = near
        if near {
            addSubview(title)
            if let slash { addSubview(slash) }
            if let audio { addSubview(audio) }
            addSubview(closeButton)
            closeButton.isHidden = !isHovered
            update(nil)
            needsLayout = true
        } else {
            for view in [title, slash, audio, closeButton] { view?.removeFromSuperview() }
        }
    }

    // VoiceOver reads a row's title label; a row without one says the same itself.
    override func isAccessibilityElement() -> Bool { !isNear }
    override func accessibilityRole() -> NSAccessibility.Role? { isNear ? super.accessibilityRole() : .staticText }
    override func accessibilityValue() -> Any? { isNear ? super.accessibilityValue() : tab.arcSidebarTitle }

    private func makeTitle() -> NSTextField {
        let title = NSTextField(labelWithString: "")
        // SF 14 regular, ellipsis at the end (measured on Arc 1.174).
        title.font = .systemFont(ofSize: 14, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        title.cell?.usesSingleLineMode = true
        return title
    }

    private func makeCloseButton() -> ArcIconButton {
        let button = ArcIconButton(symbol: "xmark", size: 11, weight: .bold)
        button.cornerRadius = 6
        button.tintColor = ArcColor.muted
        button.onClick = { [unowned self] in self.chrome.close(self.tab) }
        return button
    }

    private func makeSlash() -> NSTextField {
        let slash = NSTextField(labelWithString: "/")
        slash.font = .systemFont(ofSize: 15, weight: .regular)
        slash.textColor = ArcColor.slash
        addSubview(slash, positioned: .above, relativeTo: title)
        self.slash = slash
        return slash
    }

    private func makeAudio() -> ArcIconButton {
        let audio = ArcIconButton(symbol: "speaker.wave.2.fill", size: 11)
        audio.cornerRadius = 5
        audio.tintColor = ArcColor.muted
        audio.onClick = { [tab] in tab.setMuted(!tab.isMuted) }
        addSubview(audio, positioned: .below, relativeTo: closeButton)
        self.audio = audio
        return audio
    }

    override func update(_ field: Tab.Field?) {
        guard isNear else { return }   // all of it once it comes near
        super.update(field)
        if field == nil || field == .title || field == .url {
            title.stringValue = tab.arcSidebarTitle
        }
        var relayout = false
        if field == nil || field == .url || field == .title {
            let moved = movedAway
            if moved != showsSlash {
                showsSlash = moved
                if moved { (slash ?? makeSlash()).isHidden = false } else { slash?.isHidden = true }
                relayout = true
            }
        }
        if field == nil || field == .audio {
            let shows = tab.isAudible || tab.isMuted
            if shows {
                (audio ?? makeAudio()).setSymbol(tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 11)
            }
            if shows != showsAudio { showsAudio = shows; audio?.isHidden = !shows; relayout = true }
        }
        if field == nil || field == .loading { needsDisplay = true; updateTitleStyle() }
        if field == nil || field == .url {
            closeButton.setSymbol(tab.kind == .normal ? "xmark" : "minus", size: 11, weight: .bold)
        }
        if relayout { needsLayout = true }
    }

    private func updateTitleStyle() {
        title.textColor = titleInk ?? (isCurrent ? ArcColor.titleSelected : ArcColor.title)
        title.alphaValue = !isSleeping ? 1 : effectiveAppearance.arcIsOnGlass ? 0.86 : 0.70
    }

    override func currentChanged() { if isNear { updateTitleStyle() } }

    override func hoverChanged() {
        super.hoverChanged()
        guard isNear else { return }
        closeButton.isHidden = !isHovered
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard isNear else { return }
        let h = bounds.height
        var x: CGFloat = 10
        CATransaction.arcWithoutAnimation {
            icon.frame = CGRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
        }
        x += 16
        if showsSlash {
            slash?.frame = NSRect(x: x + 3, y: (h - 19) / 2, width: 8, height: 19)
            x += 11
        }
        if showsAudio {
            audio?.frame = NSRect(x: x + 3, y: (h - 20) / 2, width: 20, height: 20)
            x += 23
        }
        x += 8   // + the label's 2 pt inset: text at 36 (Arc: 44 from the window edge)
        let trailing: CGFloat = closeButton.isHidden ? 10 : 34   // text runs to 12 pt from the end (Arc)
        closeButton.frame = NSRect(x: bounds.width - 30, y: (h - 24) / 2, width: 24, height: 24)
        let titleHeight: CGFloat = 18
        title.frame = NSRect(x: x, y: floor((h - titleHeight) / 2) + 0.5, width: max(0, bounds.width - x - trailing), height: titleHeight)
    }

    override func updateLayer() {
        guard isNear else { return }
        super.updateLayer()
        updateTitleStyle()
        guard let layer else { return }
        layer.cornerRadius = ArcMetrics.itemRadius
        let fill: NSColor?
        if isCurrent { fill = chrome.model.isPrivate ? ArcColor.privateTabCurrent : ArcColor.tabCurrent } else if isPressed { fill = ArcColor.itemPressed }
        else if rowState == .multiSelected { fill = ArcColor.tabMultiSelected }
        else if rowState == .visible { fill = ArcColor.tabContentVisible }
        else if isHovered { fill = ArcColor.itemHovered } else { fill = nil }
        layer.backgroundColor = fill?.cgColor
        if isCurrent {
            layer.shadowColor = ArcColor.tabShadow.cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 1.5
            layer.shadowOffset = CGSize(width: 0, height: 1)
            // No shadowPath: Core Animation follows the continuous corners (one row).
            layer.shadowPath = nil
        } else {
            layer.shadowOpacity = 0
        }
    }

    // The favicon of a pinned tab that wandered off resets it.
    override func clickHitsAccessory(_ event: NSEvent) -> Bool {
        guard showsSlash else { return false }
        let point = convert(event.locationInWindow, from: nil)
        return point.x < 10 + 16 + 14
    }

    override func accessoryClicked(_ event: NSEvent) {
        tab.resetToHome()
        chrome.select(tab)
    }
}

// MARK: - Favorite tile

/// A favorites grid tile: a 46 pt tall rounded well with the favicon centred;
/// the current favorite is near-white with a ring in the palette's accent.
final class ArcFavoriteTile: ArcTabItemView {
    private let audio = ArcIconLayer()
    var accent: NSColor = .clear { didSet { if isCurrent { needsDisplay = true } } }

    override init(tab: Tab, chrome: ArcChrome) {
        super.init(tab: tab, chrome: chrome)
        layer?.addSublayer(audio)
        audio.isHidden = true
        update(nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func update(_ field: Tab.Field?) {
        super.update(field)
        if field == nil || field == .title { setAccessibilityLabel(tab.displayTitle) }   // the hover card shows it
        if field == nil || field == .audio {
            let shows = tab.isAudible || tab.isMuted
            audio.isHidden = !shows
            if shows {
                audio.setSymbol(tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 9,
                                scale: window?.backingScaleFactor ?? 2)
            }
            needsLayout = true
        }
        if field == nil || field == .loading { needsDisplay = true }
    }

    override func layout() {
        super.layout()
        let size: CGFloat = bounds.width > 70 ? 20 : 16
        CATransaction.arcWithoutAnimation {
            icon.frame = CGRect(x: round((bounds.width - size) / 2), y: round((bounds.height - size) / 2),
                                width: size, height: size)
            audio.frame = CGRect(x: bounds.width - 17, y: 4, width: 13, height: 13)
        }
    }

    override func updateLayer() {
        super.updateLayer()
        guard let layer else { return }
        layer.cornerRadius = ArcMetrics.itemRadius
        audio.tint = ArcColor.muted.cgColor
        if isCurrent {
            layer.backgroundColor = ArcColor.tabCurrent.cgColor
            layer.borderWidth = 2
            layer.borderColor = accent.cgColor
            layer.shadowColor = ArcColor.tabShadow.cgColor
            layer.shadowOpacity = 0.6
            layer.shadowRadius = 1.5
            layer.shadowOffset = CGSize(width: 0, height: 1)
        } else {
            let fill = isPressed ? ArcColor.itemPressed : rowState == .multiSelected ? ArcColor.tabMultiSelected
                : rowState == .visible ? ArcColor.tabContentVisible : isHovered ? ArcColor.itemHovered : ArcColor.itemBackground
            layer.backgroundColor = fill.cgColor
            layer.borderWidth = 0
            layer.shadowOpacity = 0
        }
    }

    override var hoverCardDelay: TimeInterval { 0.5 }

    /// Clicking the current favorite after it wandered off goes back home.
    override func clicked() {
        if isCurrent, movedAway { tab.resetToHome() }
        chrome.select(tab)
    }
}
