import AppKit

/// Resolved (CGColor) tab colors for one appearance; recomputed by the strip
/// on appearance changes, shared by all tab layers.
struct BraveTabColors {
    var active: CGColor
    var hover: CGColor
    var separator: CGColor
    var pinnedStroke: CGColor
    var foreground: CGColor
    var inactiveForeground: CGColor
    var favicon: CGColor
    var closeHover: CGColor
    var throbber: CGColor
    /// Tells one set of colors from the next (BraveTabLayer.applyColors).
    let generation: Int
    @MainActor private static var generations = 0

    @MainActor
    init(view: NSView, palette: BravePalette) {
        Self.generations += 1
        generation = Self.generations
        active = view.cg(palette.activeTab)
        hover = view.cg(palette.hoveredTab)
        separator = view.cg(palette.tabSeparator)
        pinnedStroke = view.cg(palette.pinnedStroke)
        foreground = view.cg(palette.tabForeground)
        inactiveForeground = view.cg(palette.inactiveTabForeground)
        favicon = view.cg(palette.defaultFavicon)
        closeHover = view.cg(palette.closeHover)
        throbber = view.cg(palette.throbber)
    }
}

/// Accessibility stand-in for a layer-drawn tab (VoiceOver: "tab, selected").
/// The strips keep one per tab and refresh it on each query (no new elements per
/// query); "Close tab" is a custom action.
final class BraveTabAccessibility: NSAccessibilityElement {
    private(set) weak var tab: Tab?
    var onPress: () -> Void
    var onClose: (() -> Void)?

    @MainActor
    init(tab: Tab, frame: NSRect, parent: Any, onPress: @escaping () -> Void, onClose: (() -> Void)? = nil) {
        self.tab = tab
        self.onPress = onPress
        self.onClose = onClose
        super.init()
        setAccessibilityRole(.radioButton)
        setAccessibilitySubrole(.tabButtonSubrole)
        setAccessibilityParent(parent)
        if onClose != nil {
            setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Close tab") { [weak self] in
                guard let close = self?.onClose else { return false }
                close()
                return true
            }])
        }
        update(frame: frame)
    }

    /// Current title, selection and screen frame.
    @MainActor
    func update(frame: NSRect) {
        guard let tab else { return }
        var label = tab.isNewTabPage ? "New Tab" : tab.displayTitle
        // Chromium: "<title> - Part of group <name>".
        if let group = tab.owner?.group(for: tab) {
            label += " - Part of group \(group.title.isEmpty ? "Unnamed group" : group.title)"
        }
        if tab.kind != .normal { label += ", pinned" }
        setAccessibilityLabel(label)
        setAccessibilityValue(tab === tab.owner?.selectedTab)
        setAccessibilityFrame(frame)
    }

    override func accessibilityPerformPress() -> Bool { onPress(); return true }
}

/// Accessibility stand-in for a layer-drawn button (group header).
final class BraveLayerButtonAccessibility: NSAccessibilityElement {
    var onPress: () -> Void

    @MainActor
    init(label: String, parent: Any, onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityParent(parent)
    }

    override func accessibilityPerformPress() -> Bool { onPress(); return true }
}

/// Keeps one accessibility element per key across queries.
@MainActor
struct AccessibilityCache<Key: Hashable, Element: AnyObject> {
    private var elements: [Key: Element] = [:]

    mutating func element(for key: Key, make: () -> Element) -> Element {
        if let element = elements[key] { return element }
        let element = make()
        elements[key] = element
        return element
    }

    /// Drops elements whose key is gone.
    mutating func keep(_ keys: Set<Key>) { elements = elements.filter { keys.contains($0.key) } }
}

/// One tab, drawn entirely with CALayers (no NSView per tab): pill, separator,
/// favicon or throbber, fading title, audio indicator and close button.
/// Frame changes inside an animated CATransaction animate every part together.
@MainActor
final class BraveTabLayer: CALayer {
    let tab: Tab
    private(set) var isPinned = false
    var isActive = false
    var isHovered = false
    var closeHovered = false
    var closePressed = false
    var showsSeparator = true
    var isClosing = false

    /// The parts are made when the tab first comes into view (`fill`): with hundreds of tabs most
    /// are scrolled away, and making and drawing them took a window's space switch over 40 ms.
    private(set) var isFilled = false
    private var scale: CGFloat = 2
    private var colors: BraveTabColors?
    private lazy var pill = CALayer()
    private lazy var separator = CALayer()
    private lazy var favicon = CALayer()
    private lazy var defaultIcon = IconLayer()
    private lazy var throbber = CAShapeLayer()
    private lazy var titleClip = CALayer()
    private lazy var title = CATextLayer()
    private lazy var fade = CAGradientLayer()
    private lazy var closeCircle = CALayer()
    private lazy var closeIcon = IconLayer()
    private lazy var audioIcon = IconLayer()
    private var titleText = ""
    private var showsTitle = false
    private var titleWidth: CGFloat = 0
    private(set) var isSpinning = false
    /// The favicon image currently rasterized into `favicon` (by identity): structure
    /// changes refresh every tab, and re-rasterizing unchanged icons was most of that cost.
    private weak var shownFavicon: NSImage?
    private var shownDefaultIcon: BraveIcons.Name?

    /// What the last `applyColors` and `layoutParts` went by. The strip calls both for every tab on
    /// each selection, hover and close; one or two tabs change, and setting some 30 layer properties
    /// to what they already were adds up with a hundred tabs.
    private struct ColorState: Equatable {
        let generation: Int
        let isActive, isHovered, isClosing, isPinned, showsSeparator, closeLit: Bool
    }
    private struct PartsState: Equatable {
        let size: CGSize
        let titleWidth: CGFloat
        let isActive, isHovered, isClosing, isPinned, isAudible, isMuted, spins: Bool
    }
    private var appliedColors: ColorState?
    private var laidOutParts: PartsState?

    /// Hit rects in this layer's coordinates (empty when hidden).
    private(set) var closeRect = CGRect.zero
    private(set) var audioRect = CGRect.zero

    static let titleFont = NSFont.systemFont(ofSize: 12)

    init(tab: Tab) {
        self.tab = tab
        super.init()
        masksToBounds = true
        isPinned = tab.kind != .normal
    }

    /// Makes the parts and lays them out for the current bounds, without animation.
    func fill() {
        guard !isFilled else { return }
        isFilled = true
        withoutAnimation {
            makeParts()
            setScale(scale)
            update(all: true)
            if let colors { applyColors(colors) }
            layoutParts()
        }
    }

    private func makeParts() {
        pill.cornerRadius = 8
        addSublayer(pill)
        addSublayer(separator)
        favicon.contentsGravity = .resizeAspect
        favicon.minificationFilter = .trilinear
        addSublayer(favicon)
        addSublayer(defaultIcon)
        throbber.fillColor = nil
        throbber.lineWidth = 2
        throbber.lineCap = .round
        throbber.path = CGPath(ellipseIn: CGRect(x: 1.5, y: 1.5, width: 13, height: 13), transform: nil)
        throbber.strokeEnd = 0.7
        throbber.isHidden = true
        addSublayer(throbber)
        title.font = Self.titleFont
        title.fontSize = 12
        title.truncationMode = .none
        title.isWrapped = false
        title.alignmentMode = .left
        titleClip.masksToBounds = true
        titleClip.addSublayer(title)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        addSublayer(titleClip)
        closeCircle.cornerRadius = 10
        addSublayer(closeCircle)
        closeIcon.set(.tabClose, size: 16)
        addSublayer(closeIcon)
        addSublayer(audioIcon)
    }

    override init(layer: Any) {
        let other = layer as! BraveTabLayer
        tab = other.tab
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setScale(_ scale: CGFloat) {
        self.scale = scale
        contentsScale = scale
        guard isFilled else { return }
        for layer in [title, favicon, titleClip] { layer.contentsScale = scale }
    }

    // MARK: Content

    /// Refreshes content from the tab. Cheap; only touches what changed.
    func update(all: Bool = false, field: Tab.Field? = nil) {
        isPinned = tab.kind != .normal
        guard isFilled else { return }
        if all || field == .title || field == .url {
            let text = tab.isNewTabPage ? "New Tab" : tab.displayTitle
            if titleText != text {
                titleText = text
                if showsTitle { title.string = text }
                titleWidth = ceil((text as NSString).size(withAttributes: [.font: Self.titleFont]).width)
            }
        }
        if all || field == .favicon || field == .url || field == .loading {
            // A tab that hasn't loaded yet (restored, asleep) has no favicon of its own:
            // the cached icon for its site, as the vertical sidebar shows.
            if let image = tab.favicon ?? FaviconStore.shared.cachedIcon(for: tab.url ?? tab.homeURL) {
                if image !== shownFavicon || favicon.contents == nil {
                    favicon.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
                    shownFavicon = image
                }
                favicon.isHidden = false
                defaultIcon.isHidden = true
            } else {
                if favicon.contents != nil { favicon.contents = nil }
                shownFavicon = nil
                favicon.isHidden = true
                defaultIcon.isHidden = false
                let isInternal = tab.isNewTabPage || tab.url?.scheme == InternalPages.scheme
                let name: BraveIcons.Name = isInternal ? .kiteMark : .globe
                if name != shownDefaultIcon {
                    defaultIcon.set(name, size: 16)
                    shownDefaultIcon = name
                }
            }
        }
        if all || field == .loading || field == .audio { updateSpinner() }
        if all || field == .audio {
            if tab.isMuted { audioIcon.set(.volumeOff, size: 16) } else { audioIcon.set(.volumeOn, size: 16) }
        }
    }

    private var showsThrobber: Bool { tab.isLoading && !isClosing }

    private func updateSpinner() {
        let spin = showsThrobber && !(isPinned && (tab.isAudible || tab.isMuted))
        throbber.isHidden = !spin
        guard spin != isSpinning else { return }
        isSpinning = spin
        if spin {
            let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
            rotation.fromValue = 0
            rotation.toValue = CGFloat.pi * 2
            rotation.duration = 0.9
            rotation.repeatCount = .infinity
            rotation.isRemovedOnCompletion = false
            throbber.add(rotation, forKey: "spin")
        } else {
            throbber.removeAnimation(forKey: "spin")
        }
    }

    // MARK: Appearance

    func applyColors(_ colors: BraveTabColors) {
        self.colors = colors
        guard isFilled else { return }
        let state = ColorState(generation: colors.generation, isActive: isActive, isHovered: isHovered, isClosing: isClosing,
                               isPinned: isPinned, showsSeparator: showsSeparator, closeLit: closeHovered || closePressed)
        guard state != appliedColors else { return }
        appliedColors = state
        let background: CGColor? = isActive ? colors.active : (isHovered && !isClosing) ? colors.hover : nil
        pill.backgroundColor = background
        if isPinned && !isActive {
            pill.borderWidth = 1
            pill.borderColor = colors.pinnedStroke
        } else {
            pill.borderWidth = 0
        }
        separator.backgroundColor = colors.separator
        separator.opacity = showsSeparator && !isPinned ? 1 : 0
        title.foregroundColor = isActive ? colors.foreground : colors.inactiveForeground
        defaultIcon.fillColor = colors.favicon
        closeIcon.fillColor = colors.foreground
        audioIcon.fillColor = isActive ? colors.foreground : colors.inactiveForeground
        closeCircle.backgroundColor = closeHovered || closePressed ? colors.closeHover : nil
        throbber.strokeColor = colors.throbber
    }

    // MARK: Layout

    /// Lays out the parts for the current bounds (call inside a transaction).
    func layoutParts() {
        guard isFilled else { return }
        let state = PartsState(size: bounds.size, titleWidth: titleWidth, isActive: isActive, isHovered: isHovered,
                               isClosing: isClosing, isPinned: isPinned, isAudible: tab.isAudible, isMuted: tab.isMuted,
                               spins: showsThrobber)
        guard state != laidOutParts else { return }
        laidOutParts = state
        let w = bounds.width, h = bounds.height
        let pillRect = CGRect(x: 3, y: 4, width: max(0, w - 6), height: max(0, h - 8))
        let leading: CGFloat = 15    // favicon x
        let trailing: CGFloat = 11   // close icon right edge inset
        pill.frame = pillRect
        separator.frame = CGRect(x: w - 1.5, y: (h - 16) / 2, width: 1, height: 16)

        let iconY = ((h - 16) / 2).rounded()
        let compact = isPinned || pillRect.width <= 36
        let narrow = pillRect.width < 50
        // Brave shows the close button on the active / hovered tab.
        let contentsWidth = w - leading - trailing
        let closeVisible = !isPinned && !isClosing && (isActive || (isHovered && contentsWidth >= 68))
        let hasAudio = tab.isAudible || tab.isMuted
        let pinnedAudio = isPinned && hasAudio
        let iconVisible = !pinnedAudio && !(closeVisible && narrow)
        let iconX: CGFloat = compact || (!closeVisible && pillRect.width < 40) ? ((w - 16) / 2).rounded() : leading
        let iconRect = CGRect(x: iconX, y: iconY, width: 16, height: 16)
        // The throbber replaces the favicon while loading.
        let spinning = showsThrobber
        for layer in [favicon, defaultIcon, throbber] as [CALayer] {
            layer.frame = iconRect
            layer.opacity = iconVisible && (layer === throbber) == spinning ? 1 : 0
        }

        var titleRight = w - trailing
        if closeVisible {
            let closeX = narrow ? ((w - 16) / 2).rounded() : w - trailing - 16
            closeIcon.frame = CGRect(x: closeX, y: iconY, width: 16, height: 16)
            closeCircle.frame = CGRect(x: closeX - 2, y: iconY - 2, width: 20, height: 20)
            closeRect = closeCircle.frame.insetBy(dx: -2, dy: -2)
            titleRight = closeX - 6
        } else {
            closeIcon.frame = CGRect(x: w - trailing - 16, y: iconY, width: 16, height: 16)
            closeCircle.frame = closeIcon.frame.insetBy(dx: -2, dy: -2)
            closeRect = .zero
        }
        closeIcon.opacity = closeVisible ? 1 : 0
        closeCircle.opacity = closeVisible ? 1 : 0

        let audioVisible = pinnedAudio || (hasAudio && !compact && pillRect.width >= 72)
        if audioVisible {
            let audioX = pinnedAudio ? iconRect.minX : titleRight - 16
            audioIcon.frame = CGRect(x: audioX, y: iconY, width: 16, height: 16)
            audioRect = audioIcon.frame.insetBy(dx: -3, dy: -4)
            titleRight = audioX - 4
        } else {
            audioIcon.frame = CGRect(x: titleRight - 16, y: iconY, width: 16, height: 16)
            audioRect = .zero
        }
        audioIcon.opacity = audioVisible ? 1 : 0

        let titleX = leading + 16 + 8
        let titleWidthAvailable = max(0, titleRight - titleX)
        let titleVisible = !compact && titleWidthAvailable > 4
        showsTitle = titleVisible
        // Not drawn for a tab too narrow to show it.
        if titleVisible, (title.string as? String) != titleText { withoutAnimation { title.string = titleText } }
        titleClip.opacity = titleVisible ? 1 : 0
        titleClip.frame = CGRect(x: titleX, y: ((h - 16) / 2).rounded(), width: titleWidthAvailable, height: 16)
        title.frame = CGRect(x: 0, y: 0, width: max(titleWidth, titleWidthAvailable), height: 16)
        if titleWidth > titleWidthAvailable, titleWidthAvailable > 0 {
            let fadeWidth = min(24, titleWidthAvailable)
            fade.frame = titleClip.bounds
            fade.locations = [NSNumber(value: Double((titleWidthAvailable - fadeWidth) / titleWidthAvailable)), 1]
            if titleClip.mask == nil { titleClip.mask = fade }
        } else if titleClip.mask != nil {
            titleClip.mask = nil
        }
    }
}
