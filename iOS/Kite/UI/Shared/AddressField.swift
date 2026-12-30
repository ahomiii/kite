import UIKit

/// The address field both chromes use: shows the site (host, lock) when idle, the full
/// URL selected when editing, and sends what was typed to the browser.
@MainActor
final class AddressField: UIView, UITextFieldDelegate {
    let textField = UITextField()
    private let displayLabel = UILabel()
    private let lockView = UIImageView()
    let progressView = UIProgressView(progressViewStyle: .bar)
    private let background = UIView()

    var onSubmit: ((String) -> Void)?
    var onBeginEditing: (() -> Void)?
    var onEndEditing: (() -> Void)?
    var onTextChange: ((String) -> Void)?

    private(set) var isEditing = false
    private var fullURL = ""
    /// Room kept free at the sides while not editing, for buttons a chrome puts over the
    /// field (iPad: page menu, Reader, reload). The host stays centered when it fits.
    var idleInsets = UIEdgeInsets.zero { didSet { if idleInsets != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        background.backgroundColor = Design.fieldFill
        background.layer.cornerRadius = Design.fieldRadius
        background.layer.cornerCurve = .continuous
        background.isUserInteractionEnabled = false
        addSubview(background)

        textField.delegate = self
        textField.font = Design.font(.body)
        textField.placeholder = "Search or enter website name"
        textField.keyboardType = .webSearch
        textField.returnKeyType = .go
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.clearButtonMode = .whileEditing
        textField.textContentType = .URL
        textField.alpha = 0
        textField.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        textField.accessibilityIdentifier = "addressField"
        addSubview(textField)

        displayLabel.font = Design.font(.body, weight: .medium)
        displayLabel.textAlignment = .center
        displayLabel.textColor = Design.textPrimary
        displayLabel.lineBreakMode = .byTruncatingHead
        displayLabel.text = "Search or enter website name"
        displayLabel.isUserInteractionEnabled = false
        addSubview(displayLabel)

        lockView.image = Design.symbol("lock.fill", size: 11, weight: .semibold)
        lockView.tintColor = Design.textSecondary
        lockView.contentMode = .center
        lockView.isHidden = true
        addSubview(lockView)

        progressView.progressTintColor = Design.accent
        progressView.trackTintColor = .clear
        progressView.alpha = 0
        progressView.isUserInteractionEnabled = false
        addSubview(progressView)

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        background.frame = bounds
        textField.frame = bounds.insetBy(dx: 12, dy: 0)
        let labelSize = displayLabel.sizeThatFits(bounds.size)
        let lockWidth: CGFloat = lockView.isHidden ? 0 : 16
        let minX = max(12, idleInsets.left), maxX = bounds.width - max(12, idleInsets.right)
        let width = max(0, min(labelSize.width + lockWidth, maxX - minX))
        let x = min(max((bounds.width - width) / 2, minX), maxX - width)
        lockView.frame = CGRect(x: x, y: 0, width: lockWidth, height: bounds.height)
        displayLabel.frame = CGRect(x: x + lockWidth, y: 0, width: width - lockWidth, height: bounds.height)
        progressView.frame = CGRect(x: Design.fieldRadius, y: bounds.height - 2.5, width: bounds.width - 2 * Design.fieldRadius, height: 2.5)
    }

    /// Shows the tab's page (when not editing).
    func show(tab: Tab?) {
        fullURL = tab?.isBlank == false ? (tab?.url?.absoluteString ?? "") : ""
        let host = Self.displayText(for: tab)
        displayLabel.text = host.isEmpty ? "Search or enter website name" : host
        // A host keeps its end (the domain); a title its beginning.
        displayLabel.lineBreakMode = tab?.url?.host?.isEmpty == false ? .byTruncatingHead : .byTruncatingTail
        displayLabel.textColor = host.isEmpty ? Design.textSecondary : Design.textPrimary
        lockView.isHidden = !(tab?.url?.scheme == "https") || host.isEmpty
        if !isEditing { textField.text = fullURL }
        setNeedsLayout()
    }

    /// What the idle field shows for a page: `Tab.addressText` (its host; for a page without
    /// one a short name: blob: its creator, data: "Data URL", a file its name). Never the
    /// page's title: a page chooses that, and could name another site (docs/ios-security.md).
    static func displayText(for tab: Tab?) -> String {
        guard let tab, !tab.isBlank else { return "" }
        return tab.displayHost
    }

    func setProgress(_ value: Double, loading: Bool) {
        if loading {
            progressView.alpha = 1
            progressView.setProgress(Float(max(value, 0.1)), animated: value > 0.1)
        } else {
            progressView.setProgress(1, animated: true)
            UIView.animate(withDuration: 0.25, delay: 0.15) { self.progressView.alpha = 0 } completion: { _ in
                self.progressView.setProgress(0, animated: false)
            }
        }
    }

    @objc private func tapped() { beginEditing() }

    func beginEditing() {
        guard !isEditing else { return }
        textField.becomeFirstResponder()
    }

    func endEditing() { textField.resignFirstResponder() }

    @objc private func textChanged() { onTextChange?(textField.text ?? "") }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        isEditing = true
        textField.text = fullURL
        UIView.animate(withDuration: 0.15) {
            self.textField.alpha = 1
            self.displayLabel.alpha = 0
            self.lockView.alpha = 0
        }
        DispatchQueue.main.async { textField.selectAll(nil) }
        onBeginEditing?()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        isEditing = false
        UIView.animate(withDuration: 0.15) {
            self.textField.alpha = 0
            self.displayLabel.alpha = 1
            self.lockView.alpha = 1
        }
        onEndEditing?()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let text = textField.text ?? ""
        textField.resignFirstResponder()
        onSubmit?(text)
        return false
    }
}
