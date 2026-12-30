import UIKit

/// A capsule of glass: Liquid Glass (`UIGlassEffect`) on iOS 26+, the system chrome blur
/// before. `setMaterialized(false)` dissolves the glass (iOS 26 animates it), the way
/// Safari's bar buttons appear and disappear.
@MainActor
final class KiteGlassView: UIVisualEffectView {
    private let interactive: Bool
    /// Tint for the private look (nil: clear glass).
    var tint: UIColor? { didSet { if isMaterialized { effect = makeEffect() } } }
    private(set) var isMaterialized = true
    /// Corner radius; nil: capsule (half the shorter side).
    var cornerRadiusOverride: CGFloat? { didSet { applyCorners() } }

    init(interactive: Bool = false) {
        self.interactive = interactive
        super.init(effect: nil)
        effect = makeEffect()
        applyCorners()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func makeEffect() -> UIVisualEffect {
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = interactive
            glass.tintColor = tint
            return glass
        }
        return UIBlurEffect(style: .systemChromeMaterial)
    }

    func setMaterialized(_ on: Bool) {
        guard on != isMaterialized else { return }
        isMaterialized = on
        effect = on ? makeEffect() : nil
        if #unavailable(iOS 26.0) { backgroundColor = .clear }
    }

    private func applyCorners() {
        if #available(iOS 26.0, *) {
            if let radius = cornerRadiusOverride {
                cornerConfiguration = .uniformCorners(radius: .fixed(radius))
            } else {
                cornerConfiguration = .capsule()
            }
        } else {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if #unavailable(iOS 26.0) {
            layer.cornerCurve = .continuous
            layer.cornerRadius = cornerRadiusOverride ?? min(bounds.width, bounds.height) / 2
            clipsToBounds = true
        }
    }
}

/// A round glass button (Safari 26's back / tabs / close buttons).
@MainActor
final class KiteGlassButton: UIView {
    let glass = KiteGlassView(interactive: true)
    let button = UIButton(type: .system)

    init(symbol: String, label: String, size: CGFloat = 19, weight: UIImage.SymbolWeight = .medium) {
        super.init(frame: .zero)
        addSubview(glass)
        button.setImage(Design.symbol(symbol, size: size, weight: weight), for: .normal)
        button.accessibilityLabel = label
        button.tintColor = Design.textPrimary
        glass.contentView.addSubview(button)
    }

    /// A text button (Done).
    init(title: String, label: String? = nil) {
        super.init(frame: .zero)
        addSubview(glass)
        var configuration = UIButton.Configuration.plain()
        configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: Design.font(.body, weight: .semibold)]))
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        button.configuration = configuration
        button.accessibilityLabel = label ?? title
        glass.contentView.addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        button.frame = glass.contentView.bounds
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fitting = button.sizeThatFits(size)
        return CGSize(width: max(fitting.width, size.height), height: size.height)
    }

    func setShown(_ shown: Bool) {
        glass.setMaterialized(shown)
        button.alpha = shown ? 1 : 0
        isUserInteractionEnabled = shown
        accessibilityElementsHidden = !shown
    }
}

/// A visual effect view that lets touches through where it has no control (glass
/// containers around the bars).
@MainActor
final class PassthroughEffectView: UIVisualEffectView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self || hit === contentView ? nil : hit
    }

    /// `UIGlassContainerEffect` on iOS 26 (nearby glass shapes merge and morph), no
    /// effect before.
    static func glassContainer(spacing: CGFloat) -> PassthroughEffectView {
        if #available(iOS 26.0, *) {
            let effect = UIGlassContainerEffect()
            effect.spacing = spacing
            return PassthroughEffectView(effect: effect)
        }
        return PassthroughEffectView(effect: nil)
    }
}
