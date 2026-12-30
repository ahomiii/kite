import UIKit

/// A site's icon in Kite's tile: the favicon on a soft rounded tile (large touch icons
/// fill it), a letter on a tint when the site has none, or a symbol (folders).
@MainActor
final class LibraryIconView: UIView {
    private let imageView = UIImageView()
    private let letterLabel = UILabel()
    private var token = UUID()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        layer.borderWidth = 1 / UIScreen.main.scale
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        letterLabel.textAlignment = .center
        letterLabel.textColor = .white
        addSubview(letterLabel)
        isAccessibilityElement = false
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: LibraryIconView, _: UITraitCollection) in self.updateColors() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var tint: UIColor?
    private var fills = false

    private func updateColors() {
        layer.borderColor = (tint == nil ? Design.tileStroke : UIColor.clear).resolvedColor(with: traitCollection).cgColor
        backgroundColor = tint ?? Design.tileFill
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width * 0.26
        let inset = fills ? 0 : bounds.width * 0.2
        imageView.frame = bounds.insetBy(dx: inset, dy: inset)
        letterLabel.frame = bounds
        letterLabel.font = Design.rounded(bounds.width * 0.5, weight: .semibold)
    }

    /// The icon of `url` (looked up now, filled in when it arrives).
    func show(url: URL?, title: String) {
        let token = UUID()
        self.token = token
        showLetter(url: url, title: title)
        guard let url else { return }
        DataSources.favicon(url) { [weak self] image in
            guard let self, self.token == token, let image else { return }
            self.show(image: image)
        }
    }

    func show(symbol: String, color: UIColor? = nil) {
        token = UUID()
        tint = nil
        fills = false
        letterLabel.isHidden = true
        imageView.isHidden = false
        imageView.image = Design.symbol(symbol, size: 15, weight: .medium)
        imageView.contentMode = .center
        imageView.tintColor = color ?? Design.accent
        updateColors()
        setNeedsLayout()
    }

    private func show(image: UIImage) {
        tint = nil
        // Touch icons (≥ 64 px) fill the tile; favicons sit inside it.
        fills = image.size.width * image.scale >= 64
        imageView.contentMode = fills ? .scaleAspectFill : .scaleAspectFit
        imageView.image = image
        imageView.isHidden = false
        letterLabel.isHidden = true
        updateColors()
        setNeedsLayout()
    }

    private func showLetter(url: URL?, title: String) {
        tint = LetterTile.color(for: url.map(URLText.host) ?? title)
        fills = false
        imageView.image = nil
        imageView.isHidden = true
        letterLabel.isHidden = false
        letterLabel.text = LetterTile.letter(for: url, title: title)
        updateColors()
        setNeedsLayout()
    }
}

/// One row of the library: icon, title, subtitle (site / date), and for the reading
/// list an unread dot.
@MainActor
final class LibraryCell: UITableViewCell {
    static let reuseID = "LibraryCell"
    let icon = LibraryIconView()
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    private let dot = UIView()
    private let stack = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        titleLabel.font = Design.font(.body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Design.textPrimary
        subtitleLabel.font = Design.font(.subheadline)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = Design.textSecondary
        stack.axis = .vertical
        stack.spacing = 1
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        dot.backgroundColor = Design.accent
        dot.layer.cornerRadius = 4
        for view in [icon, stack, dot] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        let iconSize = UIFontMetrics(forTextStyle: .body).scaledValue(for: 30)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -7),
            icon.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: iconSize),
            icon.heightAnchor.constraint(equalToConstant: iconSize),
            stack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
        ])
        separatorInset.left = 20 + iconSize + 12
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, subtitle: String?, url: URL?, titleLines: Int = 1, unread: Bool = false) {
        titleLabel.text = title
        titleLabel.numberOfLines = titleLines
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        icon.show(url: url, title: title)
        dot.isHidden = !unread
        accessoryType = .none
        accessibilityLabel = [unread ? "Unread" : nil, title, subtitle].compactMap { $0 }.joined(separator: ", ")
    }

    func configureFolder(title: String, count: Int, symbol: String = "folder") {
        titleLabel.text = title
        titleLabel.numberOfLines = 1
        subtitleLabel.text = count == 1 ? "1 bookmark" : "\(count) bookmarks"
        subtitleLabel.isHidden = false
        icon.show(symbol: symbol)
        dot.isHidden = true
        accessoryType = .disclosureIndicator
        accessibilityLabel = "\(title), folder, \(subtitleLabel.text ?? "")"
    }
}
