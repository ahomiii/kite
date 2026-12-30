import UIKit

/// The start page of a private tab, after the Mac's `PrivateNewTabPage`: a deep private
/// backdrop with fine flowing lines, the Kite mark in the private violet and a short
/// explanation. No picture, no favorites, nothing from the normal session.
@MainActor
final class StartPagePrivateView: UIView {
    private let backdrop = CAGradientLayer()
    private let waves = CAShapeLayer()
    private var wavesSize = CGSize.zero
    private let scroll = UIScrollView()
    private let mark = UIImageView()
    private let title = UILabel()
    private let body = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Design.privateChrome
        backdrop.colors = [Design.startPagePrivateTop.cgColor, Design.startPagePrivateBottom.cgColor]
        layer.addSublayer(backdrop)
        waves.fillColor = nil
        waves.strokeColor = UIColor.white.withAlphaComponent(0.06).cgColor
        waves.lineWidth = 1
        layer.addSublayer(waves)
        for layer in [backdrop, waves] as [CALayer] {
            layer.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull()]
        }

        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .onDrag
        scroll.contentInsetAdjustmentBehavior = .always
        addSubview(scroll)
        mark.image = StartPageMark.image(size: 48)
        mark.tintColor = Design.privateAccent
        mark.contentMode = .scaleAspectFit
        title.text = "Private Browsing"
        title.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold), maximumPointSize: 32)
        title.textColor = .white
        title.textAlignment = .center
        title.accessibilityTraits = .header
        body.text = "Kite won’t remember the pages you visit, your search history or your AutoFill information after you close your private tabs. Trackers and ads stay blocked."
        body.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15), maximumPointSize: 24)
        body.textColor = UIColor.white.withAlphaComponent(0.7)
        body.textAlignment = .center
        body.numberOfLines = 0
        for view in [mark, title, body] { scroll.addSubview(view) }
        mark.isAccessibilityElement = false
        accessibilityIdentifier = "privateStartPage"
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: StartPagePrivateView, _: UITraitCollection) in
            self.title.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold), maximumPointSize: 32)
            self.body.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15), maximumPointSize: 24)
            self.setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        if bounds.size != wavesSize {
            wavesSize = bounds.size
            waves.frame = bounds
            waves.path = Self.wavePath(size: bounds.size)
        }
        scroll.frame = bounds
        let safe = scroll.adjustedContentInset
        let width = min(bounds.width - safe.left - safe.right - 48, 420)
        let x = ((bounds.width - width) / 2).rounded()
        let titleHeight = ceil(title.font.lineHeight)
        let bodyHeight = ceil(body.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let groupHeight = 48 + 18 + titleHeight + 8 + bodyHeight
        // The Mac centers its group at 34 % of the page; the visible page here is between the bars.
        let visible = bounds.height - safe.top - safe.bottom
        let top = max(24, (visible * 0.36 - groupHeight / 2).rounded())
        mark.frame = CGRect(x: (bounds.width - 48) / 2, y: top, width: 48, height: 48)
        title.frame = CGRect(x: x, y: mark.frame.maxY + 18, width: width, height: titleHeight)
        body.frame = CGRect(x: x, y: title.frame.maxY + 8, width: width, height: bodyHeight)
        scroll.contentSize = CGSize(width: bounds.width, height: body.frame.maxY + 24)
    }

    /// The Mac's fine flowing lines (`PrivateNewTabPage.wavePath`), fewer on a small screen.
    static func wavePath(size: CGSize) -> CGPath {
        let path = CGMutablePath()
        let lines = size.height > 900 ? 46 : 34
        for i in 0..<lines {
            let t = CGFloat(i) / CGFloat(lines - 1)
            let base = -size.height * 0.15 + t * size.height * 1.3
            let amplitude = size.height * (0.10 + 0.08 * t)
            let phase = t * 1.4
            var x: CGFloat = 0
            var first = true
            while x <= size.width + 20 {
                let u = x / max(size.width, 1)
                let y = base - amplitude * sin(u * .pi * 1.2 + phase) + size.height * 0.12 * u * u
                if first { path.move(to: CGPoint(x: x, y: y)); first = false } else { path.addLine(to: CGPoint(x: x, y: y)) }
                x += 12
            }
        }
        return path
    }
}
