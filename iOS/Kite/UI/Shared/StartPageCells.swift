import UIKit

// The start page's cells: site tiles (the Mac's Horizontal new tab tile), section titles
// and reading list rows. Frame layout; text over the picture is
// white with the Mac's soft shadow (drawn into the label, no offscreen shadow pass while
// scrolling), over the plain background it uses the label colours.

/// How text and glass look: over the picture, or over the plain gradient.
@MainActor
enum StartPageSurface: Equatable {
    case picture, plain

    var textColor: UIColor { self == .picture ? .white : Design.textPrimary }
    var secondaryTextColor: UIColor { self == .picture ? UIColor.white.withAlphaComponent(0.78) : Design.textSecondary }

    /// The Mac's title shadow (`0 1 4 rgba(0,0,0,.4)`), only over the picture.
    var shadow: NSShadow? {
        guard self == .picture else { return nil }
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.4)
        shadow.shadowOffset = CGSize(width: 0, height: 1)
        shadow.shadowBlurRadius = 4
        return shadow
    }

    func attributes(_ font: UIFont, color: UIColor? = nil, alignment: NSTextAlignment = .natural) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color ?? textColor, .paragraphStyle: style]
        if let shadow { attributes[.shadow] = shadow }
        return attributes
    }
}

/// The rounded glass square with a site's icon (the Mac's `TopSiteTile` box: frosted light
/// glass over the picture, Kite's tile fill over the plain background; the Mac's globe
/// when the site has no icon).
@MainActor
final class StartPageIconBox: UIView {
    private let glass = UIVisualEffectView(effect: nil)
    private let fill = UIView()
    let imageView = UIImageView()
    private var requested: URL?
    private(set) var surface: StartPageSurface = .picture
    private var applied: StartPageSurface?
    var radius: CGFloat = 18 { didSet { setNeedsLayout() } }
    var iconSide: CGFloat = 36 { didSet { setNeedsLayout() } }
    var isHovered = false { didSet { applyFill() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        glass.isUserInteractionEnabled = false
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        addSubview(glass)
        fill.isUserInteractionEnabled = false
        glass.contentView.addSubview(fill)
        imageView.layer.cornerCurve = .continuous
        imageView.layer.minificationFilter = .trilinear
        imageView.accessibilityIgnoresInvertColors = true
        addSubview(imageView)
        isUserInteractionEnabled = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: StartPageIconBox, _: UITraitCollection) in self.applyFill() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSurface(_ surface: StartPageSurface) {
        guard surface != applied else { return }
        self.surface = surface
        applied = surface
        glass.effect = surface == .picture ? UIBlurEffect(style: .systemUltraThinMaterialLight) : nil
        applyFill()
    }

    private func applyFill() {
        if surface == .picture {
            // The Mac's rgba(217, 217, 222, 0.56) over a 50 px backdrop blur; the material
            // brings part of that light, the fill the rest (hover: the Mac's 0.66).
            fill.backgroundColor = Design.startPageGlass.withAlphaComponent(isHovered ? 0.44 : 0.32)
            glass.layer.borderWidth = 0
        } else {
            fill.backgroundColor = isHovered ? Design.startPagePlainTileHover : Design.tileFill
            glass.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
            glass.layer.borderColor = Design.tileStroke.resolvedColor(with: traitCollection).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        glass.layer.cornerRadius = radius
        fill.frame = bounds
        let side = imageView.contentMode == .center ? bounds.width : iconSide
        imageView.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        imageView.layer.cornerRadius = imageView.contentMode == .center ? 0 : (iconSide * 0.22).rounded()
        imageView.layer.masksToBounds = imageView.contentMode != .center
    }

    /// The site's icon (FaviconStore through `DataSources.favicon`); the globe until it comes.
    func show(_ url: URL) {
        guard url != requested || imageView.image == nil else { return }
        requested = url
        showGlobe()
        var synchronous = true
        DataSources.favicon(url) { [weak self] image in
            guard let self, let image, self.requested == url else { return }
            self.show(image, animated: !synchronous && self.window != nil)
        }
        synchronous = false
    }

    private func showGlobe() {
        imageView.layer.removeAllAnimations()
        imageView.contentMode = .center
        imageView.image = Design.symbol("globe", size: (iconSide * 0.75).rounded(), weight: .regular)
        imageView.tintColor = surface == .picture ? Design.startPageGlobe : Design.textTertiary
        setNeedsLayout()
    }

    private func show(_ image: UIImage, animated: Bool) {
        imageView.contentMode = .scaleAspectFit
        imageView.image = image
        setNeedsLayout()
        layoutIfNeeded()
        guard animated else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.2
        imageView.layer.add(fade, forKey: "fade")
    }
}

// MARK: Site tile

/// One favorite or frequently visited site: the glass square and the title under it.
@MainActor
final class StartPageTileCell: UICollectionViewCell, UIPointerInteractionDelegate {
    static let reuseID = "StartPageTile"
    let box = StartPageIconBox()
    private let title = UILabel()
    private var metrics: StartPageMetrics?
    private var surface: StartPageSurface = .picture
    private var pressAnimator: UIViewPropertyAnimator?
    private(set) var item: SiteItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(box)
        title.numberOfLines = 1
        title.isAccessibilityElement = false
        contentView.addSubview(title)
        isAccessibilityElement = true
        accessibilityTraits = .link
        addInteraction(UIPointerInteraction(delegate: self))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: StartPageTileCell, _: UITraitCollection) in
            self.applyTitle()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: SiteItem, metrics: StartPageMetrics, surface: StartPageSurface) {
        self.item = item
        self.metrics = metrics
        self.surface = surface
        box.radius = metrics.boxRadius
        box.iconSide = metrics.icon
        box.setSurface(surface)
        box.show(item.url)
        applyTitle()
        accessibilityLabel = Self.title(for: item)
        accessibilityIdentifier = "startPageTile"
        setNeedsLayout()
    }

    static func title(for item: SiteItem) -> String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? SiteIconView.displayName(url: item.url, title: item.url.absoluteString) : title
    }

    static func titleFont(_ metrics: StartPageMetrics) -> UIFont {
        UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: metrics.titlePointSize, weight: .semibold),
                                                          maximumPointSize: metrics.titlePointSize + 5)
    }

    /// The tile's height for `metrics` (box, gap, one line of title).
    static func height(_ metrics: StartPageMetrics) -> CGFloat {
        metrics.box + metrics.titleGap + ceil(titleFont(metrics).lineHeight) + 2
    }

    private func applyTitle() {
        guard let item, let metrics else { return }
        title.attributedText = NSAttributedString(string: Self.title(for: item),
                                                  attributes: surface.attributes(Self.titleFont(metrics), alignment: .center))
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metrics else { return }
        let side = metrics.box
        box.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        box.center = CGPoint(x: bounds.width / 2, y: side / 2)
        let lineHeight = ceil(Self.titleFont(metrics).lineHeight) + 2
        // Room for the shadow at the sides; the title never runs into the next tile.
        title.frame = CGRect(x: 2, y: side + metrics.titleGap - 1, width: bounds.width - 4, height: lineHeight)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        pressAnimator?.stopAnimation(true)
        contentView.transform = .identity
        contentView.alpha = 1
        box.isHovered = false
    }

    // MARK: Press and hover

    /// Pressed: the tile settles a little and dims, a quick spring back (Reduce Motion: dim only).
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            pressAnimator?.stopAnimation(true)
            let pressed = isHighlighted
            let scale: CGFloat = pressed && !UIAccessibility.isReduceMotionEnabled ? 0.92 : 1
            let animator = UIViewPropertyAnimator(duration: pressed ? 0.18 : 0.42, dampingRatio: pressed ? 1 : 0.62) {
                self.contentView.transform = CGAffineTransform(scaleX: scale, y: scale)
                self.contentView.alpha = pressed ? 0.78 : 1
            }
            animator.isInterruptible = true
            animator.startAnimation()
            pressAnimator = animator
        }
    }

    @objc private func hover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed: box.isHovered = true
        default: box.isHovered = false
        }
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: box.bounds, cornerRadius: box.radius)
        return UIPointerStyle(effect: .lift(UITargetedPreview(view: box, parameters: parameters)))
    }

    /// The square, for the context menu's lifted preview and the drag preview.
    func targetedPreview() -> UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: box.bounds, cornerRadius: box.radius)
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: box, parameters: parameters)
    }
}

// MARK: Section title

@MainActor
final class StartPageHeaderView: UICollectionReusableView {
    static let reuseID = "StartPageHeader"
    static let kind = UICollectionView.elementKindSectionHeader
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.accessibilityTraits = .header
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    static var font: UIFont {
        UIFontMetrics(forTextStyle: .title3).scaledFont(for: .systemFont(ofSize: 20, weight: .bold), maximumPointSize: 28)
    }

    func configure(_ text: String, surface: StartPageSurface, inset: CGFloat) {
        label.attributedText = NSAttributedString(string: text, attributes: surface.attributes(Self.font))
        label.accessibilityLabel = text
        labelInset = inset
        setNeedsLayout()
    }

    private var labelInset: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = ceil(Self.font.lineHeight) + 2
        label.frame = CGRect(x: labelInset, y: bounds.height - height - 10, width: bounds.width - labelInset * 2, height: height)
    }
}

// MARK: Reading list row

@MainActor
final class StartPageReadingCell: UICollectionViewCell {
    static let reuseID = "StartPageReading"
    private let box = StartPageIconBox()
    private let title = UILabel()
    private let detail = UILabel()
    private(set) var item: SiteItem?

    static let boxSide: CGFloat = 44
    static var titleFont: UIFont { UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold), maximumPointSize: 21) }
    static var detailFont: UIFont { UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13), maximumPointSize: 18) }
    static var height: CGFloat { max(boxSide + 12, ceil(titleFont.lineHeight + detailFont.lineHeight) + 16) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.radius = (Self.boxSide * 16 / 56).rounded()
        box.iconSide = 26
        for view in [box, title, detail] { contentView.addSubview(view) }
        title.isAccessibilityElement = false
        detail.isAccessibilityElement = false
        isAccessibilityElement = true
        accessibilityTraits = .link
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: SiteItem, surface: StartPageSurface) {
        self.item = item
        box.setSurface(surface)
        box.show(item.url)
        let name = StartPageTileCell.title(for: item)
        let host = SiteIconView.displayName(url: item.url, title: "")
        title.attributedText = NSAttributedString(string: name, attributes: surface.attributes(Self.titleFont))
        detail.attributedText = NSAttributedString(string: host, attributes: surface.attributes(Self.detailFont, color: surface.secondaryTextColor))
        accessibilityLabel = "\(name), \(host)"
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Self.boxSide
        box.frame = CGRect(x: 0, y: (bounds.height - side) / 2, width: side, height: side)
        let x = side + 12
        let titleHeight = ceil(Self.titleFont.lineHeight) + 1, detailHeight = ceil(Self.detailFont.lineHeight) + 1
        let top = ((bounds.height - titleHeight - detailHeight) / 2).rounded()
        title.frame = CGRect(x: x, y: top, width: bounds.width - x, height: titleHeight)
        detail.frame = CGRect(x: x, y: top + titleHeight, width: bounds.width - x, height: detailHeight)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let pressed = isHighlighted
            UIViewPropertyAnimator(duration: pressed ? 0.12 : 0.3, dampingRatio: 1) { self.contentView.alpha = pressed ? 0.55 : 1 }.startAnimation()
        }
    }

    /// The icon square (white text would vanish on the preview's light backing).
    func targetedPreview() -> UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: box.bounds, cornerRadius: box.radius)
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: box, parameters: parameters)
    }
}
