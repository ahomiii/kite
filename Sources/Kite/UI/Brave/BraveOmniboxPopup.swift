import AppKit

/// Omnibox suggestions dropdown (spec §4), built like Chromium's
/// `RoundedOmniboxResultsFrame`: a borderless child panel whose frame wraps
/// the focused omnibox *and* the rows, so the two read as one white card with
/// a single elevation-16 shadow. The top part is transparent (the omnibox in
/// the window below shows through and clicks pass to it); rows are 40 pt with
/// a full-width highlight. Rows are reused; one tracking area for hover.
@MainActor
final class BraveOmniboxPopup: NSPanel {
    var palette: BravePalette { didSet { content.needsDisplay = true; rows.forEach { $0.palette = palette } } }
    var onActivate: ((Int, NSEvent?) -> Void)?
    /// A click in the transparent omnibox area (forwarded to the omnibox).
    var onTopAreaMouseDown: ((NSEvent) -> Void)?
    private(set) var selectedIndex = 0
    private var hoveredIndex: Int?
    private let content = PopupContent()
    private var rows: [Row] = []
    private(set) var count = 0
    static let rowHeight: CGFloat = 40
    static let padding: CGFloat = 4
    /// BraveRoundedOmniboxResultsFrame uses high emphasis (4 pt).
    static let cornerRadius: CGFloat = 4
    /// Room around the card for the shadow (the window itself has none).
    static let margin = NSEdgeInsets(top: 12, left: 20, bottom: 28, right: 20)
    /// Height of the omnibox the card wraps.
    var topHeight: CGFloat = 32 { didSet { content.needsLayout = true } }

    init(palette: BravePalette) {
        self.palette = palette
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        appearance = palette.appearance
        content.popup = self
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Card height below the omnibox.
    var contentHeight: CGFloat { CGFloat(count) * Self.rowHeight + Self.padding * 2 }

    /// Window frame (screen coordinates) for an omnibox at `omnibox` (screen rect).
    func frame(wrapping omnibox: NSRect) -> NSRect {
        let m = Self.margin
        let cardHeight = omnibox.height + contentHeight
        return NSRect(x: omnibox.minX - m.left, y: omnibox.maxY - cardHeight - m.bottom,
                      width: omnibox.width + m.left + m.right, height: cardHeight + m.top + m.bottom)
    }

    func show(_ suggestions: [Suggestion], selected: Int) {
        appearance = palette.appearance ?? parent?.contentView?.effectiveAppearance
        count = min(suggestions.count, 10)
        while rows.count < count {
            let row = Row(palette: palette)
            rows.append(row)
            content.addSubview(row)
        }
        for (index, row) in rows.enumerated() {
            row.isHidden = index >= count
            if index < count { row.configure(suggestions[index]) }
        }
        hoveredIndex = nil
        select(selected)
        content.needsLayout = true
        content.needsDisplay = true
    }

    func select(_ index: Int) {
        selectedIndex = index
        for (i, row) in rows.enumerated() {
            row.isSelected = i == index
            row.isHovered = hoveredIndex == i
        }
    }

    fileprivate func setHovered(_ index: Int?) {
        guard hoveredIndex != index else { return }
        hoveredIndex = index
        for (i, row) in rows.enumerated() { row.isHovered = index == i }
    }

    #if DEBUG
    func testHoverRow(_ index: Int?) { setHovered(index) }
    #endif

    /// Card rect in content coordinates (flipped).
    fileprivate var cardRect: CGRect {
        let m = Self.margin
        return CGRect(x: m.left, y: m.top, width: max(0, content.bounds.width - m.left - m.right),
                      height: max(0, content.bounds.height - m.top - m.bottom))
    }

    fileprivate var rowsTop: CGFloat { cardRect.minY + topHeight + Self.padding }

    fileprivate func layoutRows() {
        let card = cardRect
        for (index, row) in rows.enumerated() where index < count {
            row.frame = NSRect(x: card.minX, y: rowsTop + CGFloat(index) * Self.rowHeight, width: card.width, height: Self.rowHeight)
        }
    }

    fileprivate func row(at point: NSPoint) -> Int? {
        let card = cardRect
        guard point.x >= card.minX, point.x < card.maxX, point.y >= rowsTop else { return nil }
        let index = Int((point.y - rowsTop) / Self.rowHeight)
        return index < count ? index : nil
    }

    fileprivate func isInTopArea(_ point: NSPoint) -> Bool {
        let card = cardRect
        return card.contains(point) && point.y < card.minY + topHeight
    }

    // MARK: Views

    private final class PopupContent: NSView {
        weak var popup: BraveOmniboxPopup?
        /// Shadow of the whole card, masked to the outside so the transparent
        /// omnibox area stays clear.
        private let shadowLayer = CALayer()
        private let shadowMask = CAShapeLayer()
        /// The card below the omnibox (rows background).
        private let body = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
            shadowLayer.shadowOffset = CGSize(width: 0, height: 4)
            shadowLayer.shadowRadius = 9
            shadowLayer.shadowColor = NSColor.black.cgColor
            shadowMask.fillRule = .evenOdd
            shadowLayer.mask = shadowMask
            body.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            for layer in [shadowLayer, shadowMask, body] { layer.actions = BraveButton.noActions }
            layer?.addSublayer(shadowLayer)
            layer?.addSublayer(body)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            guard let popup else { return }
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            withoutAnimation {
                body.backgroundColor = cg(popup.palette.popup)
                shadowLayer.shadowOpacity = dark || popup.palette.isPrivate ? 0.5 : 0.22
            }
        }

        override func layout() {
            super.layout()
            guard let popup else { return }
            let card = popup.cardRect
            withoutAnimation {
                shadowLayer.frame = bounds
                let radius = min(BraveOmniboxPopup.cornerRadius, card.height / 2)
                body.cornerRadius = radius
                let cardPath = CGPath(roundedRect: card, cornerWidth: radius, cornerHeight: radius, transform: nil)
                shadowLayer.shadowPath = cardPath
                let mask = CGMutablePath()
                mask.addRect(bounds)
                mask.addPath(cardPath)
                shadowMask.frame = bounds
                shadowMask.path = mask
                body.frame = CGRect(x: card.minX, y: card.minY + popup.topHeight, width: card.width,
                                    height: max(0, card.height - popup.topHeight))
            }
            popup.layoutRows()
        }

        override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        }

        override func mouseMoved(with event: NSEvent) {
            guard let popup else { return }
            popup.setHovered(popup.row(at: convert(event.locationInWindow, from: nil)))
        }

        override func mouseExited(with event: NSEvent) {
            popup?.setHovered(nil)
        }

        override func mouseUp(with event: NSEvent) {
            guard let popup, let index = popup.row(at: convert(event.locationInWindow, from: nil)) else { return }
            popup.onActivate?(index, event)
        }

        override func mouseDown(with event: NSEvent) {
            guard let popup else { return }
            if popup.isInTopArea(convert(event.locationInWindow, from: nil)) { popup.onTopAreaMouseDown?(event) }
        }

        /// Only the card takes clicks; the shadow margin passes them through.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let popup, let superview else { return nil }
            let local = convert(point, from: superview)
            return popup.cardRect.contains(local) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class Row: NSView {
        var palette: BravePalette { didSet { needsDisplay = true; refreshText() } }
        var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
        var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
        private let icon = IconLayer()
        private let image = CALayer()
        private let label = NSTextField(labelWithString: "")
        private var suggestion: Suggestion?
        private var shownFavicon: NSImage?

        init(palette: BravePalette) {
            self.palette = palette
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
            image.contentsGravity = .resizeAspect
            layer?.addSublayer(icon)
            layer?.addSublayer(image)
            label.lineBreakMode = .byTruncatingTail
            label.font = .systemFont(ofSize: 14)
            addSubview(label)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateLayer() {
            let hoverFill = isHovered ? palette.popupRow.withAlphaComponent(0.55) : nil
            layer?.backgroundColor = isSelected ? palette.popupRow.cgColor : hoverFill?.cgColor
            withoutAnimation { icon.fillColor = palette.popupIcon.cgColor }
        }

        override func viewDidChangeEffectiveAppearance() { refreshText() }

        override func layout() {
            super.layout()
            // Icon column aligned with the omnibox's site-info chip (x 2 + 6).
            withoutAnimation {
                icon.frame = CGRect(x: 8, y: 12, width: 16, height: 16)
                image.frame = icon.frame
            }
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: 36, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - 36 - 7, height: height)
        }

        func configure(_ suggestion: Suggestion) {
            let shown = self.suggestion
            self.suggestion = suggestion
            var favicon: NSImage?
            switch suggestion.kind {
            case .search:
                icon.set(.search, size: 16)
            case .history, .openTab:
                favicon = FaviconStore.shared.cachedIcon(for: suggestion.url)
                icon.set(suggestion.isBookmark ? .star : .history, size: 16)
            case .url, .command:
                favicon = FaviconStore.shared.cachedIcon(for: suggestion.url)
                icon.set(.globe, size: 16)
            }
            if favicon !== shownFavicon || shown == nil {
                shownFavicon = favicon
                withoutAnimation {
                    image.contents = favicon?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    image.isHidden = favicon == nil
                    icon.isHidden = favicon != nil
                }
            }
            // Every keystroke fills the rows two or three times (local, history, network) and most
            // keep their text: not laid out and drawn again then.
            if shown?.showsSameText(as: suggestion) != true { refreshText() }
        }

        private func refreshText() {
            guard let suggestion else { return }
            let text = NSMutableAttributedString()
            let font = NSFont.systemFont(ofSize: 14)
            var primary = palette.popupText, secondary = palette.popupSecondary, urlColor = palette.popupURL
            effectiveAppearance.performAsCurrentDrawingAppearance {
                primary = NSColor(cgColor: primary.cgColor) ?? primary
                secondary = NSColor(cgColor: secondary.cgColor) ?? secondary
                urlColor = NSColor(cgColor: urlColor.cgColor) ?? urlColor
            }
            func add(_ string: String, _ color: NSColor) {
                text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
            }
            switch suggestion.kind {
            case .search:
                add(suggestion.title, primary)
                if !suggestion.subtitle.isEmpty { add(" – \(suggestion.subtitle)", secondary) }
            case .url:
                add(suggestion.url.map(SuggestionEngine.display) ?? suggestion.title, urlColor)
            case .history, .openTab, .command:
                add(suggestion.title, primary)
                if let url = suggestion.url { add(" – ", secondary); add(SuggestionEngine.display(url), urlColor) }
            }
            label.attributedStringValue = text
        }
    }
}
