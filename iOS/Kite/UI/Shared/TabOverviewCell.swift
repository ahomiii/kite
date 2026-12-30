import UIKit

/// One tab in the overview grid: the page's snapshot on a rounded card (a placeholder
/// with the site's tile when there is none yet), a close button, the favicon and title
/// under it, and a speaker after the title while the page plays (or is muted): tap to
/// mute or unmute. Swiping the card sideways closes the tab (Safari).
@MainActor
final class TabOverviewCell: UICollectionViewCell, UIGestureRecognizerDelegate {
    static let titleHeight: CGFloat = 30
    static let cardRadius: CGFloat = 18

    let card = UIView()
    private let shadow = UIView()
    private let ring = UIView()
    private let imageView = UIImageView()
    private let placeholder = UIView()
    private let placeholderGradient = CAGradientLayer()
    private let placeholderIcon = SiteIconView()
    private let placeholderMark = UIImageView()
    private let closeButton = UIButton(type: .custom)
    private let closeBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let titleIcon = SiteIconView()
    private let titleLabel = UILabel()
    private let audioButton = UIButton(type: .system)
    private var pan: UIPanGestureRecognizer!

    var onClose: (() -> Void)?
    var onAudio: (() -> Void)?
    private(set) var tabID: UUID?
    private var isCurrent = false
    private var accent = Design.accent
    /// Height / width of the page (cards keep the page's shape).
    private var imageAspect: CGFloat = 1.4
    /// Part of the snapshot's height under the status bar (cut off, like Safari's cards).
    private var topCrop: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        shadow.layer.shadowColor = UIColor.black.cgColor
        shadow.layer.shadowOpacity = 0.12
        shadow.layer.shadowRadius = 12
        shadow.layer.shadowOffset = CGSize(width: 0, height: 4)
        shadow.isUserInteractionEnabled = false
        contentView.addSubview(shadow)

        ring.isUserInteractionEnabled = false
        ring.layer.borderWidth = 2.5
        ring.layer.cornerCurve = .continuous
        contentView.addSubview(ring)

        card.clipsToBounds = true
        card.layer.cornerRadius = Self.cardRadius
        card.layer.cornerCurve = .continuous
        card.backgroundColor = Design.pageBackground
        contentView.addSubview(card)

        placeholder.layer.addSublayer(placeholderGradient)
        placeholder.addSubview(placeholderIcon)
        placeholderMark.image = StartPageMark.image(size: 30)
        placeholder.addSubview(placeholderMark)
        card.addSubview(placeholder)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        card.addSubview(imageView)

        closeBlur.isUserInteractionEnabled = false
        closeBlur.clipsToBounds = true
        let xmark = UIImageView(image: Design.symbol("xmark", size: 11, weight: .bold))
        xmark.tintColor = Design.textSecondary
        xmark.contentMode = .center
        xmark.frame = CGRect(x: 0, y: 0, width: 26, height: 26)
        closeBlur.contentView.addSubview(xmark)
        closeButton.addSubview(closeBlur)
        closeButton.accessibilityLabel = "Close Tab"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        contentView.addSubview(closeButton)

        titleIcon.cornerFraction = 0.25
        contentView.addSubview(titleIcon)
        titleLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold), maximumPointSize: 17)
        titleLabel.textColor = Design.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        audioButton.tintColor = Design.textSecondary
        audioButton.accessibilityIdentifier = "tabAudio"
        audioButton.addAction(UIAction { [weak self] _ in self?.onAudio?() }, for: .primaryActionTriggered)
        audioButton.isHidden = true
        contentView.addSubview(audioButton)

        pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.delegate = self
        contentView.addGestureRecognizer(pan)

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(tab: Tab, isCurrent: Bool, accent: UIColor, imageAspect: CGFloat, topCrop: CGFloat) {
        self.topCrop = topCrop
        tabID = tab.id
        self.isCurrent = isCurrent
        self.accent = accent
        self.imageAspect = imageAspect
        let blank = tab.isBlank
        let title = blank ? "Start Page" : (tab.title.isEmpty ? SiteIconView.displayName(url: tab.url, title: "Untitled") : tab.title)
        titleLabel.text = title
        if blank {
            titleIcon.configure(symbol: "star.fill", tint: accent)
        } else {
            titleIcon.configure(url: tab.url, title: tab.title, favicon: tab.favicon)
        }
        if let snapshot = tab.snapshot, !blank {
            imageView.image = snapshot
            imageView.isHidden = false
            placeholder.isHidden = true
        } else {
            imageView.image = nil
            imageView.isHidden = true
            placeholder.isHidden = false
            placeholderIcon.isHidden = blank
            placeholderMark.isHidden = !blank
            placeholderIcon.configure(url: tab.url, title: tab.title, favicon: tab.favicon)
            placeholderMark.tintColor = tab.isPrivate ? Design.privateAccent : Design.accent
            let traits = traitCollection
            placeholderGradient.colors = blank
                ? (tab.isPrivate ? [Design.rgb(0x24252F).cgColor, Design.rgb(0x111218).cgColor]
                    : [Design.backdropTop.resolvedColor(with: traits).cgColor, Design.backdropBottom.resolvedColor(with: traits).cgColor])
                : [Design.tileFill.resolvedColor(with: traits).cgColor, Design.tileFill.resolvedColor(with: traits).cgColor]
        }
        if let symbol = tab.audioSymbol {
            audioButton.setImage(Design.symbol(symbol, size: 12, weight: .semibold), for: .normal)
            audioButton.isHidden = false
            audioButton.accessibilityLabel = tab.isMuted ? "Unmute Tab" : "Mute Tab"
        } else {
            audioButton.isHidden = true
        }
        ring.layer.borderColor = accent.cgColor
        ring.isHidden = !isCurrent
        shadow.layer.shadowOpacity = traitCollection.userInterfaceStyle == .dark ? 0.35 : 0.12
        accessibilityLabel = title
        accessibilityValue = isCurrent ? "Current tab" : nil
        accessibilityIdentifier = "tabCard"
        var actions = [UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in self?.onClose?(); return true }]
        if tab.audioSymbol != nil {
            actions.append(UIAccessibilityCustomAction(name: tab.isMuted ? "Unmute Tab" : "Mute Tab") { [weak self] _ in self?.onAudio?(); return true })
        }
        accessibilityCustomActions = actions
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        contentView.layer.removeAllAnimations()
        closing = false
        contentView.transform = .identity
        contentView.alpha = 1
        card.alpha = 1
        tabID = nil
        onAudio = nil
    }

    /// The card's frame (the zoom transition animates to / from it).
    var cardFrame: CGRect { card.frame }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let cardFrame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - Self.titleHeight)
        card.frame = cardFrame
        shadow.frame = cardFrame
        shadow.layer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: cardFrame.size), cornerRadius: Self.cardRadius).cgPath
        ring.frame = cardFrame.insetBy(dx: -3.5, dy: -3.5)
        ring.layer.cornerRadius = Self.cardRadius + 3.5
        // The snapshot keeps the page's width, top aligned (Safari).
        if let image = imageView.image, image.size.width > 0 {
            let height = cardFrame.width * image.size.height / image.size.width
            let crop = (height * topCrop).rounded()
            imageView.frame = CGRect(x: 0, y: -crop, width: cardFrame.width, height: max(height, cardFrame.height + crop))
        } else {
            imageView.frame = card.bounds
        }
        placeholder.frame = card.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeholderGradient.frame = placeholder.bounds
        CATransaction.commit()
        let side = min(52, cardFrame.width * 0.32)
        placeholderIcon.frame = CGRect(x: (cardFrame.width - side) / 2, y: (cardFrame.height - side) / 2, width: side, height: side)
        placeholderMark.frame = CGRect(x: (cardFrame.width - 30) / 2, y: cardFrame.height * 0.16, width: 30, height: 30)

        closeButton.frame = CGRect(x: cardFrame.maxX - 40, y: 0, width: 40, height: 40)
        closeBlur.frame = CGRect(x: 8, y: 6, width: 26, height: 26)
        closeBlur.layer.cornerRadius = 13

        let audio: CGFloat = audioButton.isHidden ? 0 : 24
        let titleWidth = min(titleLabel.sizeThatFits(CGSize(width: bounds.width, height: 30)).width, bounds.width - 24 - audio)
        let groupWidth = 16 + 6 + titleWidth + audio
        let x = (bounds.width - groupWidth) / 2
        let y = cardFrame.maxY + 8
        titleIcon.frame = CGRect(x: x, y: y + 1, width: 16, height: 16)
        titleLabel.frame = CGRect(x: x + 22, y: y, width: titleWidth, height: 18)
        // A 30 pt target around the 12 pt speaker.
        audioButton.frame = CGRect(x: titleLabel.frame.maxX + 1, y: y - 6, width: 30, height: 30)
    }

    // MARK: Swipe to close

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pan else { return super.gestureRecognizerShouldBegin(recognizer) }
        let velocity = pan.velocity(in: contentView)
        return abs(velocity.x) > abs(velocity.y) * 1.4
    }

    /// Where the card started when the finger came down (a card still springing back is
    /// caught where it is).
    private var panStart: CGFloat = 0
    private var closing = false

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard !closing else { return }
        let width = bounds.width
        switch pan.state {
        case .began:
            panStart = contentView.layer.presentation()?.affineTransform().tx ?? contentView.transform.tx
            contentView.layer.removeAllAnimations()
            follow(panStart)
        case .changed:
            follow(panStart + pan.translation(in: self).x)
        case .ended, .cancelled:
            let x = panStart + pan.translation(in: self).x
            let velocity = pan.velocity(in: self).x
            // Where the card would come to rest: closes past half its width (or a flick that way).
            let projected = x + velocity * 0.18
            let close = pan.state == .ended && abs(projected) > width * 0.5 && (velocity == 0 || (velocity > 0) == (x > 0))
            let target = close ? (x >= 0 ? 1 : -1) * (width + 60) : 0
            let remaining = abs(target - x)
            // The controller's close plays the haptic.
            if close { closing = true }
            Design.spring(close ? 0.26 : Design.cardSpring, velocity: abs(velocity) / max(remaining, 30)) {
                self.contentView.transform = CGAffineTransform(translationX: target, y: 0)
                self.contentView.alpha = close ? 0 : 1
            } completion: { _ in
                guard close else { return }
                self.closing = false
                self.onClose?()
            }
        default: break
        }
    }

    private func follow(_ x: CGFloat) {
        contentView.transform = CGAffineTransform(translationX: x, y: 0)
        contentView.alpha = 1 - min(abs(x) / (bounds.width * 1.6), 0.6)
    }
}

/// A pinned tab in the overview's pinned row: a compact tile with the site's icon (the
/// page's name under it), the current one ringed in the accent, a speaker badge while it
/// plays. Tap selects, touch and hold opens the tab menu (Unpin Tab first).
@MainActor
final class TabOverviewPinnedCell: UICollectionViewCell {
    static let radius: CGFloat = 14
    static let titleHeight: CGFloat = 22

    static func height(for width: CGFloat) -> CGFloat { (width * 0.72).rounded() + titleHeight }

    let tile = UIView()
    private let ring = UIView()
    private let icon = SiteIconView()
    private let label = UILabel()
    private let audioBadge = UIImageView()
    private(set) var tabID: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        ring.layer.borderWidth = 2.5
        ring.layer.cornerCurve = .continuous
        ring.isUserInteractionEnabled = false
        contentView.addSubview(ring)
        tile.backgroundColor = Design.tileFill
        tile.layer.cornerRadius = Self.radius
        tile.layer.cornerCurve = .continuous
        tile.layer.borderWidth = 0.5
        contentView.addSubview(tile)
        icon.cornerFraction = 0.22
        tile.addSubview(icon)
        audioBadge.contentMode = .center
        audioBadge.tintColor = Design.textSecondary
        tile.addSubview(audioBadge)
        label.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12, weight: .medium), maximumPointSize: 15)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Design.textSecondary
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        contentView.addSubview(label)
        isAccessibilityElement = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TabOverviewPinnedCell, _: UITraitCollection) in
            self.tile.layer.borderColor = Design.tileStroke.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(tab: Tab, isCurrent: Bool, accent: UIColor) {
        tabID = tab.id
        let name = tab.isBlank ? "Start Page" : (tab.title.isEmpty ? SiteIconView.displayName(url: tab.url, title: "Untitled") : tab.title)
        label.text = name
        if tab.isBlank { icon.configure(symbol: "star.fill", tint: accent) }
        else { icon.configure(url: tab.url, title: tab.title, favicon: tab.favicon) }
        audioBadge.image = tab.audioSymbol.flatMap { Design.symbol($0, size: 10, weight: .semibold) }
        audioBadge.isHidden = tab.audioSymbol == nil
        ring.isHidden = !isCurrent
        ring.layer.borderColor = accent.cgColor
        tile.layer.borderColor = Design.tileStroke.resolvedColor(with: traitCollection).cgColor
        accessibilityIdentifier = "pinnedTab"
        accessibilityLabel = tab.title.isEmpty ? name : tab.title
        accessibilityValue = ["Pinned", isCurrent ? "Current tab" : nil, tab.isMuted ? "Muted" : (tab.isAudible ? "Playing audio" : nil)]
            .compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = .button
        setNeedsLayout()
    }

    var tileFrame: CGRect { tile.frame }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let tileFrame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - Self.titleHeight)
        tile.frame = tileFrame
        ring.frame = tileFrame.insetBy(dx: -3.5, dy: -3.5)
        ring.layer.cornerRadius = Self.radius + 3.5
        let side = min(30, tileFrame.height * 0.5)
        icon.frame = CGRect(x: (tileFrame.width - side) / 2, y: (tileFrame.height - side) / 2, width: side, height: side)
        audioBadge.frame = CGRect(x: tileFrame.width - 22, y: 4, width: 18, height: 18)
        label.frame = CGRect(x: 0, y: tileFrame.maxY + 5, width: bounds.width, height: Self.titleHeight - 5)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        tile.alpha = 1
        tabID = nil
    }
}

/// A group's name over its search results.
@MainActor
final class TabOverviewSectionHeader: UICollectionReusableView {
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = Design.font(.headline, weight: .semibold)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Design.textPrimary
        label.accessibilityTraits = .header
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: UIEdgeInsets(top: 4, left: 0, bottom: 8, right: 0))
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let fitted = super.preferredLayoutAttributesFitting(attributes)
        fitted.frame.size.height = ceil(label.font.lineHeight) + 12
        return fitted
    }
}

/// Empty states: Private Browsing (no private tabs), no tabs, no matches.
@MainActor
final class TabOverviewEmptyView: UIView {
    private let icon = UIImageView()
    private let title = UILabel()
    private let body = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .center
        icon.layer.cornerRadius = 32
        title.font = Design.font(.title2, weight: .bold)
        title.textAlignment = .center
        title.numberOfLines = 0
        body.font = Design.font(.body)
        body.textColor = Design.textSecondary
        body.textAlignment = .center
        body.numberOfLines = 0
        for label in [title, body] { label.adjustsFontForContentSizeCategory = true }
        for subview in [icon, title, body] { addSubview(subview) }
        isUserInteractionEnabled = false
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError() }

    enum Kind { case privateBrowsing, noTabs, noMatches }

    func show(_ kind: Kind, accent: UIColor) {
        switch kind {
        case .privateBrowsing:
            icon.image = Design.symbol("hand.raised.fill", size: 26, weight: .semibold)
            title.text = "Private Browsing"
            body.text = "Kite won’t remember the pages you visit, your search history or your AutoFill information after you close your private tabs."
        case .noTabs:
            icon.image = Design.symbol("square.on.square", size: 24, weight: .semibold)
            title.text = "No Open Tabs"
            body.text = "Tap + to open a new tab."
        case .noMatches:
            icon.image = Design.symbol("magnifyingglass", size: 24, weight: .semibold)
            title.text = "No Matching Tabs"
            body.text = "No open tab’s title or address contains what you typed."
        }
        icon.tintColor = accent
        icon.backgroundColor = accent.withAlphaComponent(0.15)
        accessibilityLabel = "\(title.text ?? ""). \(body.text ?? "")"
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(bounds.width - 48, 420)
        let x = (bounds.width - width) / 2
        let titleHeight = title.sizeThatFits(CGSize(width: width, height: 400)).height
        let bodyHeight = body.sizeThatFits(CGSize(width: width, height: 800)).height
        let total = 64 + 18 + titleHeight + 8 + bodyHeight
        var y = (bounds.height - total) / 2
        icon.frame = CGRect(x: (bounds.width - 64) / 2, y: y, width: 64, height: 64)
        y += 64 + 18
        title.frame = CGRect(x: x, y: y, width: width, height: titleHeight)
        y += titleHeight + 8
        body.frame = CGRect(x: x, y: y, width: width, height: bodyHeight)
    }
}
