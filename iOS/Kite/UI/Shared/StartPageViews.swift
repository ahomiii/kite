import UIKit

// Small views the suggestions list, the tab overview and the start page share: site
// tiles (favicon or a letter on the site's colour), the site grid, the Kite mark, and
// haptics (the start page's own glass tiles are in StartPageCells.swift). Plain UIKit with
// frame layout, no Auto Layout passes and no images to decode.

// MARK: Haptics

/// The haptics Safari plays (tab switch, close, menus, refresh).
@MainActor
enum KiteHaptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func rigid() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.7) }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
}

// MARK: Kite mark

/// The Kite mark (docs/logo/kite-mark.svg) drawn as a template image: the kite with its
/// two spars cut out, and the tail.
@MainActor
enum StartPageMark {
    private static var cache: [CGFloat: UIImage] = [:]

    static func image(size: CGFloat) -> UIImage {
        if let image = cache[size] { return image }
        // The SVG's view box: 136.5 165.8 771 771.
        let scale = size / 771
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x - 136.5) * scale, y: (y - 165.8) * scale) }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            UIColor.black.setStroke()
            let kite = UIBezierPath()
            kite.move(to: p(475.1, 189.8))
            kite.addLine(to: p(729.6, 326.2))
            kite.addLine(to: p(615.9, 754.5))
            kite.addLine(to: p(314.4, 429.8))
            kite.close()
            kite.fill()
            // Spars: cut out of the sail.
            cg.setBlendMode(.clear)
            let spars = UIBezierPath()
            spars.move(to: p(475.1, 189.8)); spars.addLine(to: p(598.9, 686.6))
            spars.move(to: p(314.4, 429.8)); spars.addLine(to: p(729.6, 326.2))
            spars.lineWidth = 20 * scale
            spars.stroke()
            cg.setBlendMode(.normal)
            // Tail: from the sail's lower tip down to the left, tapering.
            let tail = UIBezierPath()
            tail.move(to: p(608.6, 725.3))
            tail.addCurve(to: p(384.0, 906.0), controlPoint1: p(596.0, 840.0), controlPoint2: p(560.0, 912.0))
            tail.lineWidth = 22 * scale
            tail.lineCapStyle = .round
            tail.stroke()
        }.withRenderingMode(.alwaysTemplate)
        cache[size] = image
        return image
    }
}

// MARK: Site tile

/// A site's icon: its favicon on a tile, or the first letter of its name on the site's
/// colour (stable per host), like Safari's Favorites.
@MainActor
final class SiteIconView: UIView {
    private let gradient = CAGradientLayer()
    private let letter = UILabel()
    private let imageView = UIImageView()
    private var requested: URL?
    /// Corner radius as a fraction of the side.
    var cornerFraction: CGFloat = 0.25

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.addSublayer(gradient)
        letter.textAlignment = .center
        letter.textColor = .white
        letter.adjustsFontSizeToFitWidth = true
        letter.minimumScaleFactor = 0.5
        addSubview(letter)
        imageView.contentMode = .scaleAspectFit
        imageView.layer.minificationFilter = .trilinear
        addSubview(imageView)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        layer.cornerRadius = side * cornerFraction
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
        letter.frame = bounds.insetBy(dx: side * 0.1, dy: 0)
        letter.font = Design.rounded(side * 0.46, weight: .semibold)
        let inset = side * 0.2
        imageView.frame = bounds.insetBy(dx: inset, dy: inset)
    }

    /// Shows the site of `url` (its favicon when the data layer has one).
    func configure(url: URL?, title: String, favicon: UIImage? = nil) {
        requested = url
        let host = Self.displayName(url: url, title: title)
        letter.text = host.first.map { String($0).uppercased() } ?? "•"
        let color = Self.color(for: url?.host ?? title)
        showLetter(color)
        if let favicon { show(favicon) ; return }
        guard let url else { return }
        DataSources.favicon(url) { [weak self] image in
            guard let self, let image, self.requested == url else { return }
            self.show(image)
        }
    }

    /// A symbol on a tinted tile (search, history, reading list rows).
    func configure(symbol: String, tint: UIColor) {
        requested = nil
        letter.text = nil
        imageView.isHidden = false
        imageView.image = Design.symbol(symbol, size: 15, weight: .semibold)
        imageView.tintColor = tint
        imageView.contentMode = .center
        gradient.colors = nil
        backgroundColor = Design.fieldFill
    }

    private func showLetter(_ color: UIColor) {
        imageView.isHidden = true
        imageView.image = nil
        imageView.contentMode = .scaleAspectFit
        letter.isHidden = false
        backgroundColor = color
        gradient.colors = [UIColor.white.withAlphaComponent(0.18).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
    }

    private func show(_ image: UIImage) {
        letter.isHidden = true
        imageView.isHidden = false
        imageView.contentMode = .scaleAspectFit
        imageView.image = image
        backgroundColor = Design.tileFill
        gradient.colors = nil
        layer.borderColor = Design.tileStroke.cgColor
    }

    static func displayName(url: URL?, title: String) -> String {
        if var host = url?.host, !host.isEmpty {
            if host.hasPrefix("www.") { host.removeFirst(4) }
            if host.hasPrefix("m.") { host.removeFirst(2) }
            return host
        }
        return title
    }

    /// Kite's tile palette; the colour is picked by a stable hash of the host (Swift's
    /// `hashValue` changes per launch).
    static let palette: [UInt32] = [0x434FCF, 0x7C5CDB, 0x2F7FE0, 0x14A3A3, 0x2E9E6B, 0xE8833A, 0xD9467A, 0xD64545, 0x5B6478, 0xC99A1E]

    static func colorIndex(for key: String) -> Int {
        var hash: UInt32 = 5381
        var text = key.lowercased()
        if text.hasPrefix("www.") { text.removeFirst(4) }
        for byte in text.utf8 { hash = (hash &<< 5) &+ hash &+ UInt32(byte) }
        return Int(hash % UInt32(palette.count))
    }

    static func color(for key: String) -> UIColor { Design.rgb(palette[colorIndex(for: key)]) }
}

// MARK: Site grid

/// Favorites / Frequently Visited: tiles with the site's name under them. Columns
/// adapt to the width (4 on iPhone portrait, more on wider screens).
@MainActor
final class SiteGridView: UIView {
    var onOpen: ((SiteItem) -> Void)?
    var menu: ((SiteItem) -> UIMenu?)?
    private(set) var items: [SiteItem] = []
    private var cells: [SiteGridCell] = []
    /// Most rows shown (0: all).
    var maxRows = 0
    var tileSide: CGFloat = 60

    func setItems(_ items: [SiteItem]) {
        self.items = items
        cells.forEach { $0.removeFromSuperview() }
        cells = items.map { item in
            let cell = SiteGridCell(item: item)
            cell.addAction(UIAction { [weak self] _ in KiteHaptics.light(); self?.onOpen?(item) }, for: .primaryActionTriggered)
            cell.addInteraction(UIContextMenuInteraction(delegate: self))
            addSubview(cell)
            return cell
        }
        setNeedsLayout()
    }

    private let spacing: CGFloat = 10
    private var labelHeight: CGFloat { ceil(Design.font(.caption2, weight: .medium).lineHeight * 2) }

    func columns(for width: CGFloat) -> Int {
        let minCell: CGFloat = tileSide + 18
        return max(4, Int((width + spacing) / (minCell + spacing)))
    }

    private func visibleCount(for width: CGFloat) -> Int {
        guard maxRows > 0 else { return items.count }
        return min(items.count, maxRows * columns(for: width))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let count = visibleCount(for: size.width)
        guard count > 0 else { return CGSize(width: size.width, height: 0) }
        let rows = Int(ceil(Double(count) / Double(columns(for: size.width))))
        let rowHeight = tileSide + 6 + labelHeight
        return CGSize(width: size.width, height: CGFloat(rows) * rowHeight + CGFloat(rows - 1) * 14)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let columns = columns(for: bounds.width)
        let cellWidth = (bounds.width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let rowHeight = tileSide + 6 + labelHeight
        let visible = visibleCount(for: bounds.width)
        for (index, cell) in cells.enumerated() {
            cell.isHidden = index >= visible
            let row = index / columns, column = index % columns
            cell.tileSide = tileSide
            cell.frame = CGRect(x: CGFloat(column) * (cellWidth + spacing), y: CGFloat(row) * (rowHeight + 14),
                                width: cellWidth, height: rowHeight)
        }
    }
}

extension SiteGridView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let cell = interaction.view as? SiteGridCell, let menu = menu?(cell.item) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let cell = interaction.view as? SiteGridCell else { return nil }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: cell.icon.bounds, cornerRadius: cell.icon.layer.cornerRadius)
        return UITargetedPreview(view: cell.icon, parameters: parameters)
    }
}

/// One tile of the grid (a control: tap opens, long-press shows the menu).
@MainActor
final class SiteGridCell: UIControl {
    let item: SiteItem
    let icon = SiteIconView()
    private let label = UILabel()
    var tileSide: CGFloat = 60

    init(item: SiteItem) {
        self.item = item
        super.init(frame: .zero)
        icon.configure(url: item.url, title: item.title)
        addSubview(icon)
        label.text = item.title.isEmpty ? SiteIconView.displayName(url: item.url, title: "") : item.title
        label.font = Design.font(.caption2, weight: .medium)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Design.textPrimary
        label.textAlignment = .center
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = label.text
        accessibilityTraits = .link
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = CGRect(x: (bounds.width - tileSide) / 2, y: 0, width: tileSide, height: tileSide)
        let labelSize = label.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        label.frame = CGRect(x: 0, y: tileSide + 6, width: bounds.width, height: min(labelSize.height, bounds.height - tileSide - 6))
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: isHighlighted ? 0.08 : 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.icon.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
                self.icon.alpha = self.isHighlighted ? 0.85 : 1
            }
        }
    }
}

// MARK: Section header

/// "Favorites", "Frequently Visited" (Safari: bold title, left aligned).
@MainActor
final class StartPageSectionHeader: UILabel {
    init(_ title: String) {
        super.init(frame: .zero)
        text = title
        font = Design.font(.title3, weight: .bold)
        adjustsFontForContentSizeCategory = true
        textColor = Design.textPrimary
        accessibilityTraits = .header
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: Site menus

@MainActor
enum SiteMenus {
    /// Long-press menu for a site tile or row: open in a new (private) tab, copy.
    static func menu(for item: SiteItem, browser: BrowserViewController) -> UIMenu {
        let url = item.url
        return UIMenu(children: [
            UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak browser] _ in
                browser?.store.open(url, isPrivate: false, select: false, afterCurrent: true)
            },
            UIAction(title: "Open in New Private Tab", image: UIImage(systemName: "hand.raised")) { [weak browser] _ in
                browser?.store.open(url, isPrivate: true, select: true)
            },
            UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.url = url },
            UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak browser] _ in
                guard let browser else { return }
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = browser.view
                sheet.popoverPresentationController?.sourceRect = CGRect(x: browser.view.bounds.midX, y: browser.view.bounds.midY, width: 1, height: 1)
                browser.presentOnTop(sheet)
            },
        ])
    }
}
