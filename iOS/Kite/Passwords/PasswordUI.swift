import UIKit
import WebKit

/// The password manager's two pieces of page UI, in Kite's glass style, shared with
/// address and card autofill (iOS/Kite/Autofill):
/// - the AutoFill bar, floating just above the keyboard while a form field is focused
///   (the saved accounts of the site, "Use Strong Password" on a sign-up field, saved
///   addresses or cards);
/// - the save banner at the top of the page after a form was sent.
@MainActor
enum PasswordUI {
    enum Suggestion {
        case login(Login, related: Bool)
        case generate(String)
        case address(SavedAddress)
        /// `site`: the payment provider's frame the card goes to, when not the page's own.
        case card(SavedCard, site: String?)

        var isAutofill: Bool {
            switch self {
            case .address, .card: true
            case .login, .generate: false
            }
        }
    }

    // MARK: Keyboard

    /// The keyboard's frame in screen coordinates (nil: not on screen).
    private(set) static var keyboardFrame: CGRect?
    private static var observing = false

    static func startObservingKeyboard() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                keyboardFrame = frame
                bar?.reposition(animated: true)
            }
        }
        center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                keyboardFrame = nil
                hideBar(for: nil)
            }
        }
    }

    // MARK: AutoFill bar

    private static weak var bar: AutofillBar?
    /// The web view whose bar is on screen (password sync refreshes it).
    static var barWebView: WKWebView? { bar?.webView }

    /// `manage`: the last entry of the "More" menu (addresses and cards: their list).
    static func showBar(_ items: [Suggestion], for webView: WKWebView, site: String,
                        manage: (title: String, open: (BrowserViewController) -> Void)? = nil, choose: @escaping (Suggestion) -> Void) {
        guard let tab = (webView as? KiteWebView)?.tab, let store = tab.store,
              let browser = BrowserViewController.forStore(store) else { return }
        bar?.removeFromSuperview()
        let view = AutofillBar(items: items, site: site, webView: webView,
                               manage: manage.map { manage in (manage.title, { [weak browser] in browser.map(manage.open) }) }) { choice in
            hideBar(for: nil)
            choose(choice)
        }
        browser.view.addSubview(view)
        bar = view
        view.reposition(animated: false)
        view.alpha = 0
        if !UIAccessibility.isReduceMotionEnabled { view.transform = CGAffineTransform(translationX: 0, y: 8) }
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            view.alpha = 1
            view.transform = .identity
        }
    }

    /// Hides the bar (of `webView` only, when given). `autofill` true / false: only an
    /// address or card bar / only a password bar (one script's "hide" never closes the
    /// other's bar).
    static func hideBar(for webView: WKWebView?, autofill: Bool? = nil) {
        guard let current = bar, webView == nil || current.webView === webView, autofill.map({ $0 == current.isAutofill }) ?? true else { return }
        bar = nil
        UIView.animate(withDuration: 0.15, animations: { current.alpha = 0 }, completion: { _ in current.removeFromSuperview() })
    }

    // MARK: Save banner

    private static weak var banner: SaveBanner?
    private static var afterBanner: [() -> Void] = []

    static func showSavePrompt(_ request: PasswordSaveRequest, in browser: BrowserViewController) {
        let manager = PasswordManager.shared
        let user = request.username.isEmpty ? "No user name" : request.username
        let site = request.origin.display
        let view: SaveBanner
        switch request.mode {
        case .save:
            view = SaveBanner(symbol: "key.fill", title: "Save Password?", detail: "\(user) · \(site)", actions: [
                .init("Never", .plain) { manager.neverSave(request) },
                .init("Not Now", .gray) {},
                .init("Save", .filled) { manager.accept(request, username: request.username) },
            ])
        case .update:
            view = SaveBanner(symbol: "key.fill", title: "Update Password?", detail: "Replace the saved password for \(user) on \(site).", actions: [
                .init("Not Now", .gray) {},
                .init("Update", .filled) { manager.accept(request, username: request.username) },
            ])
        case .saved:
            view = SaveBanner(symbol: "key.fill", title: "Password Saved", detail: "The strong password for \(site) is in your Kite passwords.", actions: [
                .init("Undo", .gray) { manager.undoSaved(request) },
                .init("OK", .filled) {},
            ], lifetime: 6)
        }
        view.accessibilityIdentifier = "savePasswordBanner"
        show(view, in: browser)
    }

    static func show(_ view: SaveBanner, in browser: BrowserViewController) {
        banner?.dismiss()
        browser.view.addSubview(view)
        banner = view
        view.present()
    }

    static var isShowingSavePrompt: Bool { banner != nil }

    /// The browser's view was laid out (a fold, a rotation, the bars changing): the banner
    /// on it follows.
    static func browserDidLayout(_ browser: BrowserViewController) {
        if let bar, bar.superview === browser.view { bar.reposition(animated: false) }
        guard let banner, banner.superview === browser.view else { return }
        banner.reposition()
    }

    /// Runs `body` once no save banner is on screen (a password's comes before an address's).
    static func afterSavePrompt(_ body: @escaping () -> Void) {
        guard banner != nil else { body(); return }
        afterBanner.append(body)
    }

    fileprivate static func bannerDidLeave(_ view: SaveBanner) {
        guard banner === view || banner == nil else { return }
        banner = nil
        let waiting = afterBanner
        afterBanner = []
        waiting.forEach { $0() }
    }
}

/// The bar above the keyboard.
@MainActor
final class AutofillBar: UIView {
    private(set) weak var webView: WKWebView?
    private let glass = Design.glassView(cornerRadius: 22, interactive: true)
    private let stack = UIStackView()
    private let items: [PasswordUI.Suggestion]
    private let manage: (title: String, open: () -> Void)?
    private let choose: (PasswordUI.Suggestion) -> Void
    var isAutofill: Bool { items.first?.isAutofill == true }

    init(items: [PasswordUI.Suggestion], site: String, webView: WKWebView, manage: (title: String, open: () -> Void)? = nil,
         choose: @escaping (PasswordUI.Suggestion) -> Void) {
        self.items = items
        self.webView = webView
        self.manage = manage
        self.choose = choose
        super.init(frame: .zero)
        accessibilityIdentifier = "autofillBar"
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)
        addSubview(glass)
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .fill
        stack.distribution = .fillEqually
        glass.contentView.addSubview(stack)

        let visible = items.count > 2 ? Array(items.prefix(1)) : items
        for item in visible { stack.addArrangedSubview(button(for: item)) }
        if items.count > 2 { stack.addArrangedSubview(moreButton(site: site)) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private struct Look {
        var symbol: String
        var title: String
        var subtitle: String
        var monospaced = false
        var label: String
    }

    private func look(_ item: PasswordUI.Suggestion) -> Look {
        switch item {
        case .login(let login, let related):
            let user = login.username.isEmpty ? "No user name" : login.username
            return Look(symbol: "key.fill", title: user, subtitle: related ? login.origin.display : "Saved in Kite",
                        label: "Fill password for \(login.username.isEmpty ? login.origin.display : login.username)")
        case .generate(let password):
            return Look(symbol: "key.horizontal.fill", title: "Use Strong Password", subtitle: password, monospaced: true, label: "Use strong password")
        case .address(let address):
            let title = address.name.isEmpty ? address.summary : address.name
            return Look(symbol: "house.fill", title: title, subtitle: address.summary, label: "Fill address of \(title)")
        case .card(let card, let site):
            let subtitle = site.map { "For \($0)" } ?? (card.expiry.isEmpty ? card.name : "Expires \(card.expiry)")
            return Look(symbol: "creditcard.fill", title: card.title, subtitle: subtitle,
                        label: "Fill \(card.network) card ending in \(card.last4)" + (site.map { " for \($0)" } ?? ""))
        }
    }

    private func button(for item: PasswordUI.Suggestion) -> UIButton {
        let look = look(item)
        var config = UIButton.Configuration.plain()
        config.imagePadding = 8
        config.titleLineBreakMode = .byTruncatingTail
        config.subtitleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.baseForegroundColor = Design.textPrimary
        let subtitleFont = Design.font(.caption1)
        config.image = Design.symbol(look.symbol, size: 14, weight: .semibold)
        config.attributedTitle = AttributedString(look.title, attributes: AttributeContainer([.font: Design.font(.subheadline, weight: .semibold)]))
        config.attributedSubtitle = AttributedString(look.subtitle, attributes: AttributeContainer([
            .font: look.monospaced ? UIFont.monospacedSystemFont(ofSize: subtitleFont.pointSize, weight: .regular) : subtitleFont,
            .foregroundColor: Design.textSecondary]))
        config.imageColorTransformer = UIConfigurationColorTransformer { _ in Design.accent }
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.choose(item) })
        button.contentHorizontalAlignment = .center
        button.accessibilityLabel = look.label
        return button
    }

    private func moreButton(site: String) -> UIButton {
        let (menuTitle, subtitle): (String, String)
        switch items.first {
        case .address: (menuTitle, subtitle) = ("Addresses", "Addresses")
        case .card: (menuTitle, subtitle) = ("Payment Cards", "Payment cards")
        default: (menuTitle, subtitle) = ("Passwords for \(site)", "Saved for \(site)")
        }
        var config = UIButton.Configuration.plain()
        config.image = Design.symbol(isAutofill ? "ellipsis.circle" : "person.crop.circle.badge.questionmark", size: 14, weight: .semibold)
        config.imagePadding = 8
        config.baseForegroundColor = Design.textPrimary
        config.attributedTitle = AttributedString("\(items.count - 1) More", attributes: AttributeContainer([.font: Design.font(.subheadline, weight: .semibold)]))
        config.attributedSubtitle = AttributedString(subtitle, attributes: AttributeContainer([.font: Design.font(.caption1), .foregroundColor: Design.textSecondary]))
        config.imageColorTransformer = UIConfigurationColorTransformer { _ in Design.accent }
        var actions: [UIMenuElement] = items.dropFirst().map { item in
            let look = look(item)
            return UIAction(title: look.title, subtitle: look.subtitle, image: UIImage(systemName: look.symbol)) { [weak self] _ in self?.choose(item) }
        }
        if let manage {
            actions.append(UIMenu(options: .displayInline, children: [UIAction(title: manage.title, image: UIImage(systemName: "gearshape")) { _ in manage.open() }]))
        }
        let button = UIButton(configuration: config)
        button.menu = UIMenu(title: menuTitle, children: actions)
        button.showsMenuAsPrimaryAction = true
        return button
    }

    /// Just above the keyboard (with a hardware keyboard: above the form bar, or the bottom
    /// of the safe area), between the side safe areas: the iPhone Duo's outer display keeps
    /// its sensor column and the round buttons beside the keyboard free.
    func reposition(animated: Bool) {
        guard let container = superview else { return }
        let safe = container.safeAreaInsets
        let left = max(safe.left, 0) + 8, right = container.bounds.width - max(safe.right, 0) - 8
        let width = min(right - left, 520)
        let height: CGFloat = max(52, UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 52))
        var bottom = container.bounds.height - container.safeAreaInsets.bottom - 8
        if let keyboard = PasswordUI.keyboardFrame, let window = container.window {
            let local = container.convert(window.convert(keyboard, from: nil), from: window)
            if local.minY < container.bounds.height { bottom = local.minY - 8 }
        }
        let frame = CGRect(x: ((left + right - width) / 2).rounded(), y: bottom - height, width: width, height: height)
        let apply = { self.frame = frame }
        if animated { UIView.animate(withDuration: 0.25, animations: apply) } else { apply() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        stack.frame = bounds.insetBy(dx: 4, dy: 3)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 22).cgPath
    }
}

/// The save banner at the top of the page: "Save Password?" (PasswordUI.showSavePrompt),
/// "Save Address?", "Save Card?" (AutofillManager). Every button closes it.
@MainActor
final class SaveBanner: UIView {
    enum Style { case plain, gray, filled }

    struct Action {
        let title: String
        let style: Style
        let run: () -> Void
        init(_ title: String, _ style: Style, run: @escaping () -> Void) {
            self.title = title
            self.style = style
            self.run = run
        }
    }

    /// Called once the banner leaves, however it was closed.
    var onDismiss: (() -> Void)?
    private let glass = Design.glassView(cornerRadius: 22)
    /// Under the text: glass alone takes the page's colours (a light page behind a dark
    /// banner washed it out), so the banner keeps a near-opaque surface, like the iPad
    /// suggestions panel.
    private let surface = UIView()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let buttons = UIStackView()
    private let lifetime: TimeInterval
    private var dismissTimer: DispatchWorkItem?
    private var leaving = false

    init(symbol: String, title: String, detail: String, actions: [Action], lifetime: TimeInterval = 30) {
        self.lifetime = lifetime
        super.init(frame: .zero)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 16
        layer.shadowOffset = CGSize(width: 0, height: 6)
        addSubview(glass)
        surface.backgroundColor = Design.bannerSurface
        surface.isUserInteractionEnabled = false
        glass.contentView.addSubview(surface)

        icon.image = SettingsCell.badge(symbol, color: Design.accent)
        icon.contentMode = .center
        titleLabel.font = Design.font(.headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Design.textPrimary
        titleLabel.text = title
        detailLabel.font = Design.font(.subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = Design.textSecondary
        detailLabel.numberOfLines = 2
        detailLabel.text = detail
        for action in actions {
            buttons.addArrangedSubview(makeButton(action.title, style: action.style) { [weak self] in
                action.run()
                self?.dismiss()
            })
        }
        buttons.axis = .horizontal
        buttons.spacing = 8
        buttons.distribution = .fillEqually
        for view in [icon, titleLabel, detailLabel, buttons] as [UIView] { glass.contentView.addSubview(view) }

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped))
        swipe.direction = .up
        addGestureRecognizer(swipe)
        accessibilityViewIsModal = false
    }

    required init?(coder: NSCoder) { fatalError() }

    private func makeButton(_ title: String, style: Style, action: @escaping () -> Void) -> UIButton {
        var config: UIButton.Configuration
        switch style {
        case .plain: config = .plain()
        case .gray: config = .gray()
        case .filled: config = .filled()
        }
        config.title = title
        config.cornerStyle = .capsule
        switch style {
        case .filled: config.baseBackgroundColor = Design.accent
        case .gray: config.baseBackgroundColor = Design.bannerButtonFill
        case .plain: break
        }
        config.baseForegroundColor = style == .filled ? Design.onAccent : Design.accent
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Design.font(.subheadline, weight: .semibold)
            return attributes
        }
        config.titleLineBreakMode = .byTruncatingTail
        return UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    }

    private var bannerHeight: CGFloat = 150

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        surface.frame = glass.contentView.bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 22).cgPath
        let inset: CGFloat = 16
        icon.frame = CGRect(x: inset, y: inset, width: 29, height: 29)
        let textX = icon.frame.maxX + 12
        let textWidth = bounds.width - textX - inset
        let titleHeight = titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        titleLabel.frame = CGRect(x: textX, y: inset - 2, width: textWidth, height: titleHeight)
        let detailHeight = detailLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        detailLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + 1, width: textWidth, height: detailHeight)
        let buttonHeight = max(36, UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 36))
        buttons.frame = CGRect(x: inset, y: max(detailLabel.frame.maxY, icon.frame.maxY) + 12, width: bounds.width - 2 * inset, height: buttonHeight)
    }

    private func measuredHeight(width: CGFloat) -> CGFloat {
        let textWidth = width - 16 - 29 - 12 - 16
        let title = titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let detail = detailLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let buttonHeight = max(36, UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 36))
        return 14 + max(title + 1 + detail, 29) + 12 + buttonHeight + 16
    }

    /// Where the banner sits in `container`: under its top safe area (the status bar or
    /// the bars), between its side safe areas (the Duo's status column), and clear of the
    /// display's rounded corners where nothing is above it (the Duo's outer display keeps
    /// its clock in a side column, so the banner reaches the top edge).
    static func frame(in bounds: CGRect, safe: UIEdgeInsets, height: (CGFloat) -> CGFloat) -> CGRect {
        let margin: CGFloat = 8
        // A 22 pt banner corner clears a 59 pt display corner from 12 pt in.
        let edge: CGFloat = 12
        let top = safe.top > 0 ? safe.top + margin : edge
        let left = safe.left > 0 ? safe.left + margin : edge
        let right = bounds.width - (safe.right > 0 ? safe.right + margin : edge)
        let width = max(0, min(right - left, 440))
        return CGRect(x: ((left + right - width) / 2).rounded(), y: top, width: width, height: height(width))
    }

    /// Follows the container's size and safe area (a fold, a rotation, the bars changing).
    func reposition() {
        guard let container = superview, !leaving else { return }
        let target = Self.frame(in: container.bounds, safe: container.safeAreaInsets) { self.measuredHeight(width: $0) }
        bannerHeight = target.height
        bounds = CGRect(origin: .zero, size: target.size)
        center = CGPoint(x: target.midX, y: target.midY)
    }

    func present() {
        guard let container = superview else { return }
        reposition()
        let y = frame.minY
        if UIAccessibility.isReduceMotionEnabled {
            alpha = 0
            UIView.animate(withDuration: 0.25) { self.alpha = 1 }
        } else {
            transform = CGAffineTransform(translationX: 0, y: -(y + bannerHeight))
            UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.3, options: [.allowUserInteraction]) {
                self.transform = .identity
            }
        }
        UIAccessibility.post(notification: .announcement, argument: [titleLabel.text, detailLabel.text].compactMap { $0 }.joined(separator: ". "))
        let timer = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dismiss() } }
        dismissTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: timer)
    }

    @objc private func swiped() { dismiss() }

    func dismiss() {
        dismissTimer?.cancel()
        guard superview != nil, !leaving else { return }
        leaving = true
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: 0.25, animations: {
            if reduceMotion { self.alpha = 0 } else {
                self.transform = CGAffineTransform(translationX: 0, y: -(self.frame.maxY + 20))
                self.alpha = 0.6
            }
        }, completion: { _ in
            self.removeFromSuperview()
            self.onDismiss?()
            PasswordUI.bannerDidLeave(self)
        })
    }
}
