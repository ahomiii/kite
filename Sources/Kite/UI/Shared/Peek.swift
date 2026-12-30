import AppKit
import WebKit

/// Peek (link preview), in every preset: a link that leaves a pinned tab's or
/// favorite's site, or any link ⇧-clicked, opens in a card floating over the page
/// instead of replacing it (with the page a hover or press loaded ahead of time). Esc, a click outside or ⌘W closes it; "Open as Tab" (⌘O) keeps it as a
/// tab, "Open in Split View" beside its opener. The Peek's tab is not in the
/// model; page commands (reload, zoom, find…) act on it while it is open
/// (`BrowserWindowController.targetTab`).
@MainActor
enum PeekPolicy {
    static func shouldPeek(from tab: Tab, to url: URL, in model: BrowserModel) -> Bool {
        guard tab.kind != .normal, model.allTabs.contains(tab), url.scheme == "http" || url.scheme == "https" else {
            return false
        }
        guard let current = tab.url ?? tab.homeURL else { return false }
        return siteKey(url) != siteKey(current)
    }

    /// Registrable-domain approximation ("mail.google.com" → "google.com",
    /// "bbc.co.uk" → "bbc.co.uk"); IP addresses and single labels stay whole.
    static func siteKey(_ url: URL) -> String {
        guard var host = url.host?.lowercased(), !host.isEmpty else { return url.absoluteString }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return host }
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let last = labels[labels.count - 1], second = labels[labels.count - 2]
        let keep = last.count == 2 && second.count <= 3 ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}

extension BrowserWindowController {
    /// The Peek on screen, if any.
    var peek: PeekView? { peekView }

    func showPeek(_ tab: Tab, opener: Tab) {
        closePeek(animated: false)
        dismissCommandBar(restoreFocus: false)
        // On screen although not selected: a crash reloads it (TabWebDelegate) instead of discarding.
        tab.keepAlive = true
        tab.isFloatingPage = true   // takes over the page a hover or press loaded ahead of time
        let view = PeekView(controller: self, tab: tab, opener: opener)
        peekView = view
        webContainer.overlay = view
        webContainer.layoutSubtreeIfNeeded()
        view.present()
        chrome?.sharedFeaturesDidChange(.peek)
    }

    func closePeek(animated: Bool = true) {
        guard let view = peekView else { return }
        peekView = nil
        view.dismiss(animated: animated) { [weak self] view in
            if self?.webContainer.overlay === view { self?.webContainer.overlay = nil }
            view.tab.close()
        }
        restoreWebFocus()
        chrome?.sharedFeaturesDidChange(.peek)
    }

    /// "Open as Tab" (⌘O): the peeked page becomes a tab next to its opener.
    func openPeekAsTab(split: Bool = false) {
        guard let view = peekView else { return }
        peekView = nil
        let tab = view.tab, opener = view.opener
        tab.keepAlive = false   // a tab like any other now (a split sets it again)
        tab.isFloatingPage = false
        // The card grows into the page: the opener stays dimmed underneath while
        // the page zooms from the card's rectangle to the page area.
        let card = view.cardRect
        let animated = !isClosing && window?.isVisible == true
        let scrimColor = view.scrimColor
        view.releasePage()
        view.dismiss(animated: false) { _ in }
        if webContainer.overlay === view { webContainer.overlay = nil }
        let anchor = model.allTabs.contains(opener) ? opener : nil
        if animated { webContainer.holdsOutgoingPage = Motion.Duration.long + 0.1 }
        if split, let anchor {
            model.insert(tab, after: anchor, select: false)
            splits.makeSplit(anchor, tab, focus: tab)
        } else {
            model.insert(tab, after: anchor, select: true)
        }
        webContainer.holdsOutgoingPage = 0
        if animated, let page = webContainer.pageView, page.superview === webContainer {
            webContainer.layoutSubtreeIfNeeded()
            let scrim = PeekScrim(frame: webContainer.bounds)
            scrim.color = scrimColor
            scrim.autoresizingMask = [.width, .height]
            webContainer.addSubview(scrim, positioned: .below, relativeTo: page)
            Motion.disappear(scrim, duration: Motion.Duration.long) { scrim.removeFromSuperview() }
            if !split { Motion.zoom(page, from: card, in: webContainer) }
        }
        if let webView = tab.webView, webView.window != nil { window?.makeFirstResponder(webView) }
        chrome?.sharedFeaturesDidChange(.peek)
    }

    /// The opener changed, closed or the space switched: the Peek goes away.
    func validatePeek() {
        guard let peek = peekView else { return }
        if model.selectedTab !== peek.opener || peek.tab.webView == nil { closePeek(animated: false) }
    }

    /// Gives keyboard focus back to the page (after the command bar or a Peek).
    func restoreWebFocus() {
        guard let window else { return }
        if let webView = (peekView?.tab ?? model.selectedTab)?.webView, webView.window === window {
            window.makeFirstResponder(webView)
        } else {
            window.makeFirstResponder(chrome?.view)
        }
    }
}

/// The page floats in a rounded card over the dimmed current page, with round
/// buttons beside its top-right corner (close, open as tab, split).
final class PeekView: NSView {
    unowned let controller: BrowserWindowController
    let tab: Tab
    let opener: Tab
    private let style: SharedStyle
    private let scrim = PeekScrim()
    private let cardShadow = NSView()
    private let card = NSView()
    private let closeButton = PeekButton(symbol: "xmark", tip: "Close (Esc)")
    private let expandButton = PeekButton(symbol: "arrow.up.left.and.arrow.down.right", tip: "Open as Tab (⌘O)")
    private let splitButton = PeekButton(symbol: "rectangle.split.2x1", tip: "Open in Split View")
    /// The peeked page's site, above the card. The address bar keeps showing the
    /// opener's URL while a Peek is open, so without it a link from a pinned tab could
    /// pass another site's page (a fake sign-in) off as the opener's.
    private let hostPill = PeekHostPill()
    private var monitor: Any?

    init(controller: BrowserWindowController, tab: Tab, opener: Tab) {
        self.controller = controller
        self.tab = tab
        self.opener = opener
        style = controller.chrome?.sharedStyle ?? .neutral
        super.init(frame: .zero)
        wantsLayer = true
        scrim.color = style.peekScrim
        scrim.onClick = { [unowned self] in self.controller.closePeek() }
        addSubview(scrim)
        cardShadow.wantsLayer = true
        addSubview(cardShadow)
        card.wantsLayer = true
        card.layer?.masksToBounds = true
        card.layer?.cornerRadius = 10
        card.layer?.cornerCurve = .continuous
        addSubview(card)
        let page = tab.makeWebView()
        page.autoresizingMask = [.width, .height]
        card.addSubview(page)
        closeButton.onClick = { [unowned self] in self.controller.closePeek() }
        expandButton.onClick = { [unowned self] in self.controller.openPeekAsTab() }
        splitButton.onClick = { [unowned self] in self.controller.openPeekAsTab(split: true) }
        for button in [closeButton, expandButton, splitButton] {
            button.style = style
            addSubview(button)
        }
        hostPill.style = style
        addSubview(hostPill)
    }

    /// The page navigated (BrowserWindowController.handle): the site label follows.
    func updateHost() { needsLayout = true }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var cardRect: NSRect { card.frame }
    var scrimColor: NSColor { style.peekScrim }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            card.layer?.backgroundColor = style.pageBackground.cgColor
            card.layer?.borderWidth = 0.5
            card.layer?.borderColor = style.pageBorder.cgColor
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            cardShadow.layer?.shadowColor = NSColor.black.cgColor
            cardShadow.layer?.shadowOpacity = dark ? 0 : 0.10
            cardShadow.layer?.shadowRadius = 2
            cardShadow.layer?.shadowOffset = CGSize(width: 0, height: 1)
        }
    }

    override func layout() {
        super.layout()
        scrim.frame = bounds
        let insetX = min(64, max(16, bounds.width * 0.07)), insetY = min(36, max(12, bounds.height * 0.045))
        // At least 30 pt above the card for the page's site.
        let top = max(insetY, 30)
        let rect = NSRect(x: insetX, y: top, width: max(0, bounds.width - insetX * 2 - 18),
                          height: max(0, bounds.height - top - insetY))
        card.frame = rect
        for page in card.subviews { page.frame = card.bounds }
        cardShadow.frame = rect
        cardShadow.layer?.shadowPath = CGPath(roundedRect: NSRect(origin: .zero, size: rect.size), cornerWidth: 10,
                                              cornerHeight: 10, transform: nil)
        let size: CGFloat = 32
        for (index, button) in [closeButton, expandButton, splitButton].enumerated() {
            button.frame = NSRect(x: rect.maxX + 9, y: rect.minY + CGFloat(index) * (size + 8), width: size, height: size)
        }
        // The committed page's host (IDN-safe, elided from the left so the registrable
        // domain stays visible); nothing until the page has committed.
        let font = hostPill.label.font ?? .systemFont(ofSize: 11.5, weight: .semibold)
        let maxWidth = max(0, rect.width - 20)
        let host = tab.displayURL.map { URLDisplay.elidedHost(of: $0, font: font, width: maxWidth) } ?? ""
        if hostPill.label.stringValue != host { hostPill.label.stringValue = host }
        hostPill.toolTip = tab.displayURL.map(URLDisplay.editString)
        hostPill.setAccessibilityLabel(host)
        hostPill.isHidden = host.isEmpty
        let width = min(ceil(hostPill.label.intrinsicContentSize.width) + 20, rect.width)
        hostPill.frame = NSRect(x: rect.minX, y: rect.minY - 25, width: max(0, width), height: 20)
    }

    func present() {
        updateColors()
        if let webView = tab.webView { window?.makeFirstResponder(webView) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            MainActor.assumeIsolated { self.controller.closePeek() }
            return nil
        }
        Motion.appear(scrim, duration: Motion.Duration.medium)
        // The card (and its shadow) rises into place; the buttons follow it.
        guard card.layer != nil else { return }
        let rise = Motion.down(14, for: card)
        for view in [card, cardShadow] {
            if let layer = view.layer { Motion.appear(view, from: Motion.scale(0.97, of: layer, dy: rise), duration: Motion.Duration.long) }
        }
        for (index, button) in [closeButton, expandButton, splitButton].enumerated() {
            if let layer = button.layer {
                Motion.appear(button, from: Motion.scale(0.8, of: layer, dy: rise), duration: Motion.Duration.medium,
                              delay: 0.04 + Double(index) * 0.025)
            }
        }
    }

    /// Hands the web view back (Open as Tab moves it into the page area).
    func releasePage() { tab.webView?.removeFromSuperview() }

    func dismiss(animated: Bool, completion: @escaping (PeekView) -> Void) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard animated, window != nil, let cardLayer = card.layer else { removeFromSuperview(); completion(self); return }
        isDismissing = true
        let sink = Motion.down(10, for: card)
        Motion.disappear(scrim, duration: Motion.Duration.short)
        for view in [cardShadow, closeButton, expandButton, splitButton, hostPill] {
            if let layer = view.layer { Motion.disappear(view, to: Motion.scale(0.97, of: layer, dy: sink)) }
        }
        Motion.disappear(card, to: Motion.scale(0.97, of: cardLayer, dy: sink)) { [weak self] in
            guard let self else { return }
            self.removeFromSuperview()
            completion(self)
        }
    }

    /// Fading out: clicks go to the page underneath.
    private var isDismissing = false

    override func hitTest(_ point: NSPoint) -> NSView? { isDismissing ? nil : super.hitTest(point) }
}

/// The dimmed page behind a Peek; a click closes it.
final class PeekScrim: NSView {
    var onClick: (() -> Void)?
    var color: NSColor = .clear { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func rightMouseDown(with event: NSEvent) { onClick?() }
    override func scrollWheel(with event: NSEvent) {}
}

/// Round button beside the Peek card.
final class PeekButton: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var onClick: (() -> Void)?
    var style = SharedStyle.neutral { didSet { needsDisplay = true } }
    private let glyph = CALayer()
    private let mask = CALayer()
    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    init(symbol: String, tip: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(tip)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        mask.contents = image
        mask.contentsGravity = .center
        glyph.mask = mask
        glyph.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        mask.actions = glyph.actions
        layer?.addSublayer(glyph)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyph.frame = bounds
        mask.frame = glyph.bounds
        mask.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    override func updateLayer() {
        guard let layer else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer.cornerRadius = bounds.width / 2
        let base = style.peekButton.usingColorSpace(.sRGB) ?? style.peekButton
        layer.backgroundColor = (pressed ? base.blended(withFraction: 0.12, of: .black) ?? base
            : hovered ? base.blended(withFraction: 0.05, of: .black) ?? base : base).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = dark ? 0.5 : 0.22
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: -1)
        layer.shadowPath = CGPath(ellipseIn: bounds, transform: nil)
        glyph.backgroundColor = style.peekButtonGlyph.cgColor
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// The Peek page's site in a small pill over the card's top-left corner, in the
/// round buttons' colors (`PeekView.layout` sets the text).
final class PeekHostPill: NSView {
    let label = NSTextField(labelWithString: "")
    var style = SharedStyle.neutral { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.lineBreakMode = .byTruncatingHead
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = style.peekButton.cgColor
        label.textColor = style.peekButtonGlyph
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 10, y: floor((bounds.height - height) / 2), width: max(0, bounds.width - 20), height: height)
    }
}
