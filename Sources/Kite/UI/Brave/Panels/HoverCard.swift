import AppKit

/// Tab hover card (Chrome/Brave): title (up to 2 lines), host and the tab's memory
/// (`TabMemory`; "Asleep" for a sleeping tab) over the engine it uses ("WebKit" or "Chromium"; a sleeping
/// tab's: the one it wakes in), 248 wide, just under the tab (Horizontal) or
/// beside the row or tile, on the page's side (Vertical: `placement` `.beside`). The chrome
/// calls `show(tab, anchor)` on hover enter and `show(nil, nil)` on exit; this
/// class owns the timing:
/// - first appearance after the preset’s hover delay, fading in;
/// - while a card is up (or was hidden < 0.3 s ago) moving to another tab
///   retargets it immediately with a short slide;
/// - hiding waits 0.1 s so tab-to-tab moves don't flicker.
/// One borderless, click-through child window, reused.
@MainActor
final class HoverCard {
    static let shared = HoverCard()

    private var window: NSPanel?
    private let surface = SurfaceView(fill: PanelColors.background, radius: 8, border: PanelColors.outline)
    private let title = makeLabel("", size: 14, weight: .semibold, lines: 2)
    private let host: PassiveLabel = {
        let label = makeLabel("", size: 13)
        label.lineBreakMode = .byTruncatingHead
        return label
    }()
    /// "Memory usage:" (or "Asleep"), then the number in a slot of its own width with
    /// tabular figures, so a new number never moves anything.
    private let memoryTitle = makeLabel("", size: 12, color: BraveTheme.textSecondary)
    private let memoryValue: PassiveLabel = {
        let label = makeLabel("", size: 12, weight: .medium, color: BraveTheme.textSecondary)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        return label
    }()
    private let engine = makeLabel("", size: 12, color: BraveTheme.textSecondary)
    private var pending: DispatchWorkItem?
    private var refresh: DispatchWorkItem?
    private var lastHidden = Date.distantPast
    private let width: CGFloat = 248
    /// The tab the card shows or is about to show.
    private weak var shownTab: Tab?
    private weak var pendingTab: Tab?

    enum Placement {
        /// Under the anchor (the Horizontal tab strip).
        case below
        /// Beside the anchor, on the side away from the nearer window edge (a sidebar row or tile).
        case beside
    }

    var isVisible: Bool { window?.isVisible ?? false }
    /// What the memory line says now (self-tests).
    var memoryLine: String { memoryTitle.stringValue + (memoryValue.stringValue.isEmpty ? "" : " " + memoryValue.stringValue) }
    var engineLine: String { engine.stringValue }
    var shownTabForTesting: Tab? { shownTab }

    private init() {
        surface.addSubview(title)
        surface.addSubview(host)
        surface.addSubview(memoryTitle)
        surface.addSubview(memoryValue)
        surface.addSubview(engine)
    }

    /// Hides the card if it shows `tab` or is about to (rows report leaving and entering in either order).
    func end(_ tab: Tab) {
        guard pendingTab === tab || (pendingTab == nil && shownTab === tab) else { return }
        show(nil, anchor: nil)
    }

    func show(_ tab: Tab?, anchor: NSView?, delay: TimeInterval = 0.5, placement: Placement = .below) {
        pending?.cancel()
        pending = nil
        pendingTab = tab
        guard let tab, let anchor, let parent = anchor.window else {
            guard let window, window.isVisible else { return }
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
            return
        }
        let visible = window?.isVisible == true
        if visible || Date().timeIntervalSince(lastHidden) < 0.3 {
            present(tab, anchor: anchor, parent: parent, animated: visible, placement: placement)
        } else {
            let work = DispatchWorkItem { [weak self, weak tab, weak anchor] in
                guard let self, let tab, let anchor, let parent = anchor.window else { return }
                self.present(tab, anchor: anchor, parent: parent, animated: false, placement: placement)
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func makeWindow() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 84),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.animationBehavior = .none
        panel.contentView = surface
        return panel
    }

    private func present(_ tab: Tab, anchor: NSView, parent: NSWindow, animated: Bool, placement: Placement) {
        let window = self.window ?? makeWindow()
        self.window = window
        shownTab = tab
        pendingTab = nil
        window.appearance = tab.isPrivate ? NSAppearance(named: .darkAqua) : parent.effectiveAppearance

        let height = layout(tab)

        let rect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        var frame: NSRect
        switch placement {
        case .below:
            frame = NSRect(x: rect.minX - 2, y: rect.minY - height + 1, width: width, height: height)
        case .beside:
            // A sidebar on the left gets the card on its right, one on the right on its left.
            let parentFrame = parent.frame
            let onLeft = rect.midX < parentFrame.midX
            frame = NSRect(x: onLeft ? rect.maxX + 8 : rect.minX - width - 8, y: rect.maxY - height + 2, width: width, height: height)
        }
        if !AppDelegate.isBackground, let screen = parent.screen {
            let visible = screen.visibleFrame
            frame.origin.x = min(max(frame.minX, visible.minX + 2), visible.maxX - width - 2)
            frame.origin.y = min(max(frame.minY, visible.minY + 2), visible.maxY - height - 2)
        }

        if window.parent !== parent {
            window.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
        }
        if animated && window.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true)
            window.alphaValue = 0
            window.orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                window.animator().alphaValue = 1
            }
        }
        window.invalidateShadow()
    }

    func hide() {
        pending?.cancel()
        pending = nil
        refresh?.cancel()
        refresh = nil
        shownTab = nil
        pendingTab = nil
        guard let window, window.isVisible else { return }
        lastHidden = Date()
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    // MARK: Memory

    /// Fills in and places every line for `tab`; the height the card needs.
    private func layout(_ tab: Tab) -> CGFloat {
        title.stringValue = tab.displayTitle
        let textW = width - 24
        // Long hosts lose labels on the left: the registrable domain stays visible.
        host.stringValue = tab.displayURL.map {
            $0.scheme == InternalPages.scheme ? $0.absoluteString
                : URLDisplay.elidedHost(of: $0, font: host.font ?? .systemFont(ofSize: 13), width: textW - 4)
        } ?? ""
        let titleH = min(title.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: textW, height: 100)).height, 36)
        title.frame = NSRect(x: 12, y: 12, width: textW, height: titleH)
        host.frame = NSRect(x: 12, y: 12 + titleH + 6, width: textW, height: 17)
        host.isHidden = host.stringValue.isEmpty
        let memoryY = 12 + titleH + (host.isHidden ? 0 : 6 + 17) + 6
        memoryTitle.stringValue = "Memory usage:"
        // The size the label itself asks for: its text and the text field's insets.
        let titleW = ceil(memoryTitle.cell!.cellSize.width) + 1
        memoryTitle.frame = NSRect(x: 12, y: memoryY, width: titleW, height: 16)
        memoryValue.frame = NSRect(x: 12 + titleW, y: memoryY, width: Self.valueSlot, height: 16)
        engine.frame = NSRect(x: 12, y: memoryY + 16 + 2, width: textW, height: 16)
        showMemory(of: tab)
        return engine.frame.maxY + 12
    }

    /// Wide enough for "1,023.9 MB" at 12 pt with tabular figures.
    private static let valueSlot: CGFloat = 72

    private func showMemory(of tab: Tab) {
        refresh?.cancel()
        refresh = nil
        let reading = TabMemory.reading(for: tab) { [weak self, weak tab] fresh in
            guard let self, let tab, self.shownTab === tab else { return }
            self.apply(fresh)
        }
        apply(reading)
        let chromium = tab.isLive ? tab.webView?.isChromium == true : tab.preferredEngine == .chromium
        engine.stringValue = chromium ? "Chromium" : "WebKit"
        // While the card stays on one tab, both lines are read again every few seconds (the tab may wake or change engine).
        let work = DispatchWorkItem { [weak self, weak tab] in
            MainActor.assumeIsolated {
                guard let self, let tab, self.shownTab === tab, self.isVisible else { return }
                self.showMemory(of: tab)
            }
        }
        refresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (reading == .pending ? 0.5 : TabMemory.refreshInterval), execute: work)
    }

    private func apply(_ reading: TabMemory.Reading) {
        switch reading {
        case .asleep:
            memoryTitle.stringValue = "Asleep"
            memoryValue.stringValue = ""
        case .pending:
            memoryTitle.stringValue = "Memory usage:"
            memoryValue.stringValue = ""
        case .bytes(let bytes):
            memoryTitle.stringValue = "Memory usage:"
            memoryValue.stringValue = TabMemory.format(bytes)
        }
    }

    #if DEBUG
    /// Self-tests and screenshots: the card as it would look for `tab` (laid out, not shown), and its surface.
    func layoutForTesting(_ tab: Tab, appearance: NSAppearance?) -> NSView {
        surface.appearance = appearance
        shownTab = tab
        let height = layout(tab)
        refresh?.cancel()
        surface.frame = NSRect(x: 0, y: 0, width: width, height: height)
        return surface
    }
    /// The memory title is drawn whole.
    var memoryTitleFitsForTesting: Bool { memoryTitle.frame.width >= memoryTitle.cell!.cellSize.width }
    var memoryValueFrameForTesting: NSRect { memoryValue.frame }
    #endif
}
