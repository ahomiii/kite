import AppKit
import WebKit

/// Zen's little window: a link opened with ⌘⌥-click (or, with the setting on, a link from
/// another app) opens in a small window of its own, with only the page and a slim bar: back,
/// the page's site, and "Open as tab", which moves the very same web view into a tab of the
/// main window (no reload). Closing the window closes the page.
///
/// Its tab belongs to the window it came from (`Tab.owner`) but is in none of its tab lists, so
/// it is in no tab strip, session, task manager or `list_tabs`, and the window is not one of
/// `AppDelegate.windows`: session restore never sees it. It takes over the page a hover or a
/// press loaded ahead of time (`Tab.isFloatingPage`, `Preloader.hostToAdopt`). A private
/// window's link opens a private little window. Background runs keep it off every display and
/// never give it focus. Its last frame is remembered (`frameKey`); it can join a full-screen
/// app's Space.
@MainActor
final class LittleWindowController: NSWindowController, NSWindowDelegate {
    /// Settings ▸ Default browser: links from other apps open in a little window (off by default).
    static let externalLinksKey = "littleWindowForExternalLinks"
    static var opensExternalLinks: Bool { UserDefaults.standard.bool(forKey: externalLinksKey) }
    /// The last frame a little window was left at (NSStringFromRect).
    static let frameKey = "littleWindowFrame"
    static let defaultSize = NSSize(width: 1200, height: 800)
    static let minimumSize = NSSize(width: 400, height: 300)
    static let barHeight: CGFloat = 28

    /// The little windows open now.
    private(set) static var all: [LittleWindowController] = []

    let tab: Tab
    /// The window model the page belongs to, kept while the little window is open (a link from
    /// another app with no window open has a model of its own until "Open as tab").
    let model: BrowserModel
    private let bar = LittleWindowBar()
    private var token: BrowserModel.Token?
    /// "Open as tab" moved the page out: closing the window must not close it.
    private var movedOut = false

    /// Opens `url` in a new little window for `opener`'s window (`model`).
    @discardableResult
    static func open(_ url: URL, from opener: Tab?, in model: BrowserModel, fromOtherApp: Bool = false) -> LittleWindowController {
        let tab = Tab(url: url, isPrivate: opener?.isPrivate ?? model.isPrivate)
        tab.owner = model
        let controller = LittleWindowController(tab: tab, model: model)
        all.append(controller)
        controller.present(activate: fromOtherApp)
        return controller
    }

    /// The little window showing `webView`'s page (Features.tab(for:)).
    static func tab(for webView: WKWebView) -> Tab? { all.first { $0.tab.webView === webView }?.tab }

    /// The page asked to close (window.close()): its little window closes. False when `tab` is in none.
    @discardableResult
    static func close(_ tab: Tab) -> Bool {
        guard let controller = all.first(where: { $0.tab === tab }) else { return false }
        controller.close()
        return true
    }

    private init(tab: Tab, model: BrowserModel) {
        self.tab = tab
        self.model = model
        let window = LittleWindow(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = Self.minimumSize
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = false
        // Opens on the Space the user is on, also beside a full-screen app.
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        window.delegate = self
        let content = LittleWindowContent()
        content.bar = bar
        content.addSubview(bar)
        window.contentView = content
        bar.onBack = { [weak self] in self?.tab.goBack() }
        bar.onOpenAsTab = { [weak self] in self?.openAsTab() }
        // The tab is shown outside any tab strip: it may take over a page loaded ahead of time.
        tab.isFloatingPage = true
        tab.keepAlive = true   // on screen although no window selects it: a crash reloads it
        let page = tab.makeWebView(size: content.pageFrame(in: NSRect(origin: .zero, size: Self.defaultSize)).size)
        content.page = page
        content.addSubview(page, positioned: .below, relativeTo: bar)
        token = model.observe { [weak self] event in
            guard let self, case .tab(let changed, let field) = event, changed === self.tab else { return }
            if field == .url || field == .navigation || field == .title || field == .security { self.updateBar() }
        }
        updateBar()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func present(activate: Bool) {
        guard let window else { return }
        window.setFrame(initialFrame(), display: false)
        if AppDelegate.isBackground {
            // Test runs and headless Kite: off every display, behind everything, never key.
            window.collectionBehavior.insert([.transient, .ignoresCycle])
            window.isExcludedFromWindowsMenu = true
            window.setFrameOrigin(AgentHeadless.offscreenOrigin)
            window.orderBack(nil)
            return
        }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        if activate { (NSApp as? KiteApplication)?.bringForward(window) }
        if let page = tab.webView { window.makeFirstResponder(page) }
    }

    /// The remembered frame when it is still on a display, else the remembered (or default) size
    /// centred on the pointer, kept on the pointer's display (Zen).
    private func initialFrame() -> NSRect {
        let saved = UserDefaults.standard.string(forKey: Self.frameKey).map(NSRectFromString) ?? .zero
        if saved.width >= Self.minimumSize.width, saved.height >= Self.minimumSize.height,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersection(saved).width >= 100 }) {
            return saved
        }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(origin: .zero, size: Self.defaultSize)
        let size = NSSize(width: min(saved.width >= Self.minimumSize.width ? saved.width : Self.defaultSize.width, area.width),
                          height: min(saved.height >= Self.minimumSize.height ? saved.height : Self.defaultSize.height, area.height))
        let x = min(max(pointer.x - size.width / 2, area.minX), area.maxX - size.width)
        let y = min(max(pointer.y - size.height / 2, area.minY), area.maxY - size.height)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func rememberFrame() {
        guard let window, !AppDelegate.isBackground, !window.styleMask.contains(.fullScreen) else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameKey)
    }

    private func updateBar() {
        bar.update(url: tab.displayURL, canGoBack: tab.canGoBack)
        window?.title = tab.displayTitle
    }

    /// "Open as tab" (⌘O): the page, as it is, becomes a tab of its window (a new one if that
    /// window was closed), selected and in front.
    func openAsTab() {
        guard !movedOut, let app = NSApp.delegate as? AppDelegate else { return }
        let target: BrowserWindowController
        if let own = app.windows.first(where: { $0.model === model }) {
            target = own
        } else if !model.isPrivate, let front = app.frontmostBrowser, !front.model.isPrivate, !AgentHeadless.isAgentModel(front.model) {
            target = front
        } else {
            target = app.openWindow(model: model)
        }
        movedOut = true
        tab.webView?.removeFromSuperview()
        tab.keepAlive = false
        tab.isFloatingPage = false
        target.model.insert(tab, after: target.model.selectedTab, select: true)
        close()
        if !AppDelegate.isBackground {
            target.window?.makeKeyAndOrderFront(nil)
            if let page = tab.webView, page.window === target.window { target.window?.makeFirstResponder(page) }
        }
    }

    // MARK: Menu commands (the responder chain reaches the key window's controller)

    @objc func openPeekInTab(_ sender: Any?) { openAsTab() }
    @objc func reloadPage(_ sender: Any?) { tab.reload() }
    @objc func hardReload(_ sender: Any?) { tab.reload(bypassCache: true) }
    @objc(kiteStopLoading:) func stopLoading(_ sender: Any?) { tab.stop() }
    @objc(kiteGoBack:) func goBack(_ sender: Any?) { tab.goBack() }
    @objc(kiteGoForward:) func goForward(_ sender: Any?) { tab.goForward() }

    // MARK: NSWindowDelegate

    func windowDidEndLiveResize(_ notification: Notification) { rememberFrame() }
    func windowDidMove(_ notification: Notification) { if window?.isVisible == true { rememberFrame() } }

    func windowWillClose(_ notification: Notification) {
        rememberFrame()
        if let token { model.removeObserver(token) }
        token = nil
        Self.all.removeAll { $0 === self }
        guard !movedOut else { return }
        tab.keepAlive = false
        tab.isFloatingPage = false
        tab.close()
    }
}

/// The little window itself: never on a display in background runs (as `BrowserWindow`).
final class LittleWindow: NSWindow {
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(BrowserWindow.hiddenSafe(frameRect, for: self), display: flag)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(BrowserWindow.hiddenSafe(NSRect(origin: point, size: frame.size), for: self).origin)
    }

    override var canBecomeKey: Bool { !AppDelegate.isBackground && super.canBecomeKey }
    override var canBecomeMain: Bool { !AppDelegate.isBackground && super.canBecomeMain }
}

/// The bar on top, the page below it.
private final class LittleWindowContent: NSView {
    weak var bar: LittleWindowBar?
    weak var page: NSView?

    /// The bar's height: the title bar's, so its buttons share the traffic lights' centre line.
    private var barHeight = LittleWindowController.barHeight

    override var isFlipped: Bool { true }

    func pageFrame(in bounds: NSRect) -> NSRect {
        NSRect(x: 0, y: barHeight, width: bounds.width, height: max(0, bounds.height - barHeight))
    }

    override func layout() {
        super.layout()
        if let close = window?.standardWindowButton(.closeButton), close.superview != nil {
            let lights = convert(close.convert(close.bounds, to: nil), from: nil)
            barHeight = max(LittleWindowController.barHeight, (lights.midY * 2).rounded())
            let zoom = window?.standardWindowButton(.zoomButton) ?? close
            bar?.leading = convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX
        }
        bar?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        page?.frame = pageFrame(in: bounds)
    }
}

/// Back, the page's site (IDN-safe, elided from the left so the registrable domain stays
/// visible), and "Open as tab". Sits beside the traffic lights, in the title bar's height.
final class LittleWindowBar: NSView {
    var onBack: (() -> Void)?
    var onOpenAsTab: (() -> Void)?
    private let back = LittleBarButton(symbol: "chevron.left", title: nil, tip: "Back")
    private let openAsTab = LittleBarButton(symbol: nil, title: "Open as tab", tip: "Open as tab (⌘O)")
    let host = NSTextField(labelWithString: "")
    private var url: URL?
    /// Where the traffic lights end (LittleWindowContent measures them).
    var leading: CGFloat = 68 { didSet { if leading != oldValue { needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        back.onClick = { [weak self] in self?.onBack?() }
        openAsTab.onClick = { [weak self] in self?.onOpenAsTab?() }
        host.font = .systemFont(ofSize: 12, weight: .semibold)
        host.textColor = .labelColor
        host.alignment = .center
        host.lineBreakMode = .byTruncatingHead
        host.cell?.usesSingleLineMode = true
        for view in [back, host, openAsTab] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// The bar is the title bar: dragging it moves the window (its buttons excepted).
    override var mouseDownCanMoveWindow: Bool { true }

    func update(url: URL?, canGoBack: Bool) {
        self.url = url
        back.isEnabled = canGoBack
        host.toolTip = url.map(URLDisplay.editString)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        // Right of the traffic lights, on their centre line.
        back.frame = NSRect(x: leading + 8, y: (height - 22) / 2, width: 26, height: 22)
        let openWidth = ceil(openAsTab.intrinsicWidth)
        openAsTab.frame = NSRect(x: bounds.width - 8 - openWidth, y: (height - 22) / 2, width: openWidth, height: 22)
        // Centred in the window, clear of both sides.
        let side = max(back.frame.maxX, bounds.width - openAsTab.frame.minX) + 12
        let width = max(0, bounds.width - side * 2)
        let font = host.font ?? .systemFont(ofSize: 12, weight: .semibold)
        let text = url.map { URLDisplay.elidedHost(of: $0, font: font, width: width) } ?? ""
        if host.stringValue != text { host.stringValue = text }
        host.setAccessibilityLabel(text)
        let textHeight = ceil(host.intrinsicContentSize.height)
        host.frame = NSRect(x: side, y: floor((height - textHeight) / 2), width: width, height: textHeight)
    }
}

/// A button of the bar: an SF Symbol or a short title on a soft rounded fill that brightens
/// on hover (light: white with a small shadow; dark: a lighter fill).
final class LittleBarButton: NSView {
    var onClick: (() -> Void)?
    var isEnabled = true { didSet { needsDisplay = true; setAccessibilityEnabled(isEnabled) } }
    private let glyph = CALayer()
    private let mask = CALayer()
    private let label: NSTextField?
    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    init(symbol: String?, title: String?, tip: String) {
        label = title.map { NSTextField(labelWithString: $0) }
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title ?? tip)
        if let symbol {
            mask.contents = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            mask.contentsGravity = .center
            glyph.mask = mask
            glyph.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
            mask.actions = glyph.actions
            layer?.addSublayer(glyph)
        }
        if let label {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.alignment = .center
            addSubview(label)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    var intrinsicWidth: CGFloat { (label?.intrinsicContentSize.width ?? 14) + 20 }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyph.frame = bounds
        mask.frame = glyph.bounds
        mask.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
        if let label {
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: 0, y: floor((bounds.height - height) / 2), width: bounds.width, height: height)
        }
    }

    override func updateLayer() {
        guard let layer else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        let lit = hovered && isEnabled && !pressed
        let fill: NSColor
        if dark {
            fill = NSColor.white.withAlphaComponent(pressed ? 0.06 : lit ? 0.16 : 0.09)
        } else {
            fill = pressed ? NSColor.black.withAlphaComponent(0.09) : lit ? .white : NSColor.black.withAlphaComponent(0.05)
        }
        // A glyph-only button shows its shape only while it can act and the pointer is on it.
        let showsShape = label != nil || lit || (pressed && isEnabled)
        layer.backgroundColor = showsShape ? fill.cgColor : NSColor.clear.cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = lit && !dark ? 0.16 : 0
        layer.shadowRadius = 1.5
        layer.shadowOffset = CGSize(width: 0, height: -0.5)
        let ink = isEnabled ? NSColor.labelColor : NSColor.tertiaryLabelColor
        effectiveAppearance.performAsCurrentDrawingAppearance { glyph.backgroundColor = ink.cgColor }
        label?.textColor = ink
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { if isEnabled { pressed = true } }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside, isEnabled { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick?()
        return true
    }
}
