import UIKit

/// The iPhone address pill (Safari 26): a glass capsule with the page menu button, the
/// site's host and reload / stop. Reader lives in the page menu, as in Safari. Loading
/// progress runs along its bottom edge. Collapsed (scrolling down) it shrinks to the host
/// alone; editing, it becomes the text field with inline completion of the top hit, drawn
/// as a highlighted suffix after the typed text (no selection handles, like Safari).
@MainActor
final class PhoneAddressPill: UIView, UITextFieldDelegate, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    let glass = KiteGlassView(interactive: true)
    let textField = UITextField()
    let menuButton = UIButton(type: .system)
    let reloadButton = UIButton(type: .system)
    private let hostGroup = UIView()
    /// Plain http only (Safari shows nothing for https).
    private let insecureView = UIImageView()
    private let hostLabel = UILabel()
    private let completionLabel = UILabel()
    private let progressClip = UIView()
    private let progressLayer = CALayer()

    var onTap: (() -> Void)?
    var onSubmit: ((_ text: String, _ completion: URL?) -> Void)?
    var onBeginEditing: (() -> Void)?
    var onEndEditing: (() -> Void)?
    var onTextChange: ((String) -> Void)?
    var onReload: (() -> Void)?
    var onStop: (() -> Void)?
    /// Long-press menu (Copy, Paste and Go…).
    var contextMenu: (() -> UIMenu?)?

    private(set) var isEditing = false
    var isCollapsed = false
    /// Swipe between tabs: the host slides with the finger.
    var swipeOffset: CGFloat = 0 { didSet { setNeedsLayout() } }
    private var fullURL = ""
    /// VoiceOver / UI tests: the site part of the pill (kept, elements must outlive a query).
    private lazy var siteElement = UIAccessibilityElement(accessibilityContainer: self)
    /// Blank tab: no reload button, the placeholder text instead of a host.
    private var isBlank = true
    private var isLoading = false
    private var progress: CGFloat = 0
    private var accent = Design.accent

    // Inline completion: what the user typed, and the suffix shown after it.
    private var typed = ""
    private var allowCompletion = false
    private var completionURL: URL?
    private var completionSuffix = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        let content = glass.contentView

        progressClip.isUserInteractionEnabled = false
        progressClip.clipsToBounds = true
        progressClip.layer.cornerCurve = .continuous
        progressLayer.backgroundColor = Design.accent.cgColor
        progressLayer.anchorPoint = .zero
        progressClip.layer.addSublayer(progressLayer)
        content.addSubview(progressClip)

        insecureView.image = Design.symbol("lock.slash", size: 12, weight: .semibold)
        insecureView.tintColor = Design.textSecondary
        insecureView.contentMode = .center
        insecureView.accessibilityLabel = "Not Secure"
        hostLabel.font = Self.hostFont
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.textColor = Design.textPrimary
        hostLabel.lineBreakMode = .byTruncatingHead
        hostLabel.textAlignment = .center
        hostGroup.isUserInteractionEnabled = false
        hostGroup.addSubview(insecureView)
        hostGroup.addSubview(hostLabel)
        content.addSubview(hostGroup)

        menuButton.setImage(Self.pageMenuGlyph, for: .normal)
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.accessibilityLabel = "Page Menu"
        menuButton.accessibilityIdentifier = "pageMenu"
        reloadButton.accessibilityIdentifier = "reload"
        reloadButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.isLoading { self.onStop?() } else { self.onReload?() }
        }, for: .primaryActionTriggered)
        for button in [menuButton, reloadButton] {
            button.tintColor = Design.textPrimary
            content.addSubview(button)
        }

        textField.delegate = self
        textField.font = Self.fieldFont
        textField.adjustsFontForContentSizeCategory = true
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
        textField.enablesReturnKeyAutomatically = true
        textField.alpha = 0
        textField.isUserInteractionEnabled = false
        textField.accessibilityIdentifier = "addressField"
        textField.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        content.addSubview(textField)

        completionLabel.font = Self.fieldFont
        completionLabel.adjustsFontForContentSizeCategory = true
        completionLabel.textColor = Design.textPrimary
        completionLabel.layer.cornerRadius = 3
        completionLabel.layer.cornerCurve = .continuous
        completionLabel.clipsToBounds = true
        completionLabel.isHidden = true
        completionLabel.isAccessibilityElement = false
        textField.addSubview(completionLabel)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)
        addInteraction(UIContextMenuInteraction(delegate: self))
        isAccessibilityElement = false
        hostGroup.isAccessibilityElement = false
        updateReloadButton()
        show(tab: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    static let collapsedScale: CGFloat = 0.78
    static var hostFont: UIFont { UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .medium), maximumPointSize: 22) }
    static var fieldFont: UIFont { UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: 23) }

    /// Safari's page menu glyph: three left-aligned lines, each shorter than the last.
    static let pageMenuGlyph: UIImage = {
        let size = CGSize(width: 18, height: 14)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.black.setFill()
            for (index, length) in [18.0, 14.0, 9.5].enumerated() {
                UIBezierPath(roundedRect: CGRect(x: 0, y: CGFloat(index) * 5.75, width: length, height: 2.25), cornerRadius: 1.125).fill()
            }
        }
        return image.withRenderingMode(.alwaysTemplate)
    }()

    private static let insecureWidth: CGFloat = 18

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        let w = bounds.width, h = bounds.height
        progressClip.frame = CGRect(x: 0, y: 0, width: w, height: h)
        progressClip.layer.cornerRadius = h / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressLayer.frame.origin = CGPoint(x: 0, y: h - 2.5)
        progressLayer.frame.size.height = 2.5
        CATransaction.commit()
        updateProgressWidth(animated: false)

        menuButton.frame = CGRect(x: 0, y: 0, width: min(48, h), height: h)
        reloadButton.frame = CGRect(x: w - 46, y: 0, width: 46, height: h)

        // Host: centered in the pill, kept clear of the buttons.
        let labelSize = hostLabel.sizeThatFits(CGSize(width: 1000, height: h))
        let insecureWidth = insecureView.isHidden ? 0 : Self.insecureWidth
        let leftLimit = isCollapsed ? 12 : menuButton.frame.maxX
        // Blank (no reload button): the placeholder may use that side too.
        let rightLimit = isCollapsed ? w - 12 : (isBlank ? w - 14 : reloadButton.frame.minX)
        // Collapsed, the host is drawn smaller (a transform), so it has more room.
        let scale: CGFloat = isCollapsed ? Self.collapsedScale : 1
        let maxWidth = max(0, rightLimit - leftLimit) / scale
        let groupWidth = min(ceil(labelSize.width) + insecureWidth, maxWidth)
        var x = (w - groupWidth * scale) / 2
        x = min(max(x, leftLimit), rightLimit - groupWidth * scale)
        let fieldX: CGFloat = 14
        // Editing: the host slides to where the field's text starts while they cross-fade.
        if isEditing { x = fieldX }
        hostGroup.bounds = CGRect(x: 0, y: 0, width: groupWidth, height: h / scale)
        hostGroup.center = CGPoint(x: x + groupWidth * scale / 2 + swipeOffset, y: h / 2)
        insecureView.frame = CGRect(x: 0, y: 0, width: insecureWidth, height: h / scale)
        hostLabel.frame = CGRect(x: insecureWidth, y: 0, width: groupWidth - insecureWidth, height: h / scale)

        let fieldFrame = CGRect(x: fieldX, y: 0, width: w - fieldX - 6, height: h)
        // Not editing, the field waits where the host is, so editing slides it into place.
        textField.frame = isEditing || isBlank ? fieldFrame : fieldFrame.offsetBy(dx: max(0, x - fieldX), dy: 0)
        layoutCompletion()
        applyStateAlphas()
    }

    /// Width of the host when collapsed (the chrome sizes the small pill to it).
    func collapsedWidth() -> CGFloat {
        let labelWidth = (ceil(hostLabel.sizeThatFits(CGSize(width: 1000, height: 40)).width)
            + (insecureView.isHidden ? 0 : Self.insecureWidth)) * Self.collapsedScale
        return min(ceil(labelWidth) + 32, 260)
    }

    private func applyStateAlphas() {
        let expanded = !isCollapsed && !isEditing
        menuButton.alpha = expanded ? 1 : 0
        reloadButton.alpha = expanded && !isBlank ? 1 : 0
        menuButton.isUserInteractionEnabled = expanded
        reloadButton.isUserInteractionEnabled = expanded && !isBlank
        hostGroup.alpha = isEditing ? 0 : max(0, 1 - abs(swipeOffset) / 160)
        hostGroup.transform = isCollapsed ? CGAffineTransform(scaleX: Self.collapsedScale, y: Self.collapsedScale) : .identity
        textField.alpha = isEditing ? 1 : 0
        progressClip.alpha = isEditing ? 0 : 1
    }

    // MARK: Content

    /// Shows the tab's site (when not editing).
    func show(tab: Tab?) {
        let blank = tab?.isBlank ?? true
        fullURL = blank ? "" : (tab?.url?.absoluteString ?? "")
        // Never the page's title: a page with no host (blob:, data:, about:) chooses its title.
        let text = AddressField.displayText(for: tab)
        isBlank = text.isEmpty
        hostLabel.text = text.isEmpty ? "Search or enter website" : text
        hostLabel.textColor = text.isEmpty ? Design.textSecondary : Design.textPrimary
        hostLabel.lineBreakMode = text.isEmpty || tab?.url?.host?.isEmpty != false ? .byTruncatingTail : .byTruncatingHead
        // The placeholder shrinks a little rather than lose its end in a narrow pill.
        hostLabel.adjustsFontSizeToFitWidth = text.isEmpty
        hostLabel.minimumScaleFactor = 0.8
        // Plain http (not an error page shown for its URL, not a local page) is marked.
        let errorPage = tab.flatMap { TabFeatures.existing($0)?.errorPage } != nil
        insecureView.isHidden = text.isEmpty || tab?.url?.scheme != "http" || errorPage
        if !isEditing { textField.text = fullURL }
        accessibilityValue = text
        setNeedsLayout()
    }

    var hostAccessibilityLabel: String { hostLabel.text ?? "" }

    func setTint(_ color: UIColor) {
        accent = color
        progressLayer.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
        completionLabel.backgroundColor = color.withAlphaComponent(0.24)
    }

    func setLoading(_ loading: Bool, progress value: Double) {
        let wasLoading = isLoading
        isLoading = loading
        if loading != wasLoading { updateReloadButton() }
        if loading {
            progressLayer.removeAnimation(forKey: "fade")
            progressLayer.opacity = 1
            progress = max(CGFloat(value), 0.08)
            updateProgressWidth(animated: wasLoading)
        } else if wasLoading {
            progress = 1
            updateProgressWidth(animated: true)
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, !self.isLoading else { return }
                self.progress = 0
                self.updateProgressWidth(animated: false)
            }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.beginTime = CACurrentMediaTime() + 0.2
            fade.duration = 0.25
            fade.fillMode = .both
            fade.isRemovedOnCompletion = false
            progressLayer.add(fade, forKey: "fade")
            CATransaction.commit()
        }
    }

    private func updateProgressWidth(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        progressLayer.frame.size.width = bounds.width * progress
        CATransaction.commit()
        if !animated, progress == 0 { progressLayer.removeAnimation(forKey: "fade") }
    }

    private func updateReloadButton() {
        reloadButton.setImage(Design.symbol(isLoading ? "xmark" : "arrow.clockwise", size: 17, weight: .medium), for: .normal)
        reloadButton.accessibilityLabel = isLoading ? "Stop" : "Reload"
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        progressLayer.backgroundColor = accent.resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Editing

    @objc private func tapped() { onTap?() }

    /// Taps on the pill's buttons (page menu, reload) are theirs, not "edit".
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view, current !== self {
            if current is UIControl, current !== textField { return false }
            view = current.superview
        }
        return true
    }

    func beginEditing() {
        guard !isEditing else { return }
        textField.isUserInteractionEnabled = true
        textField.becomeFirstResponder()
    }

    func endEditing() {
        textField.resignFirstResponder()
    }

    /// Puts `text` in the field (the suggestion list's "fill" arrow).
    func fill(_ text: String) {
        clearCompletion()
        textField.text = text
        typed = text
        allowCompletion = false
        onTextChange?(text)
    }

    @objc private func textChanged() {
        let text = textField.text ?? ""
        // Typing over the completion: keep what still matches (no flicker while the
        // suggestions catch up); deleting must not bring it back.
        allowCompletion = text.count > typed.count && text.hasPrefix(typed)
        let added = allowCompletion ? String(text.dropFirst(typed.count)) : ""
        typed = text
        if allowCompletion, !completionSuffix.isEmpty, completionSuffix.lowercased().hasPrefix(added.lowercased()),
           completionSuffix.count > added.count {
            setCompletion(String(completionSuffix.dropFirst(added.count)), url: completionURL)
        } else {
            clearCompletion()
        }
        onTextChange?(text)
    }

    /// Completes the typed text with the top hit's host inline, like Safari; with `page` (the
    /// user picked that page after this prefix: `SuggestionPicks.inlinePicks`) to its full address.
    func offerCompletion(_ url: URL?, page: Bool = false) {
        guard isEditing, allowCompletion, let url, textField.text == typed, !typed.isEmpty,
              let candidate = Self.completion(for: typed, url: url, page: page) else {
            if url == nil || !allowCompletion { clearCompletion() }
            return
        }
        setCompletion(candidate, url: url)
    }

    /// The text Return opens (what was typed plus the completion).
    var completedText: String { typed + completionSuffix }

    private func setCompletion(_ suffix: String, url: URL?) {
        completionSuffix = suffix
        completionURL = url
        completionLabel.text = suffix
        completionLabel.isHidden = suffix.isEmpty
        // The caret hides behind the highlighted completion, as with a selection.
        textField.tintColor = suffix.isEmpty ? accent : .clear
        textField.accessibilityValue = suffix.isEmpty ? nil : typed + suffix
        layoutCompletion()
    }

    private func clearCompletion() {
        guard !completionSuffix.isEmpty || completionURL != nil else { return }
        setCompletion("", url: nil)
    }

    private func layoutCompletion() {
        guard !completionSuffix.isEmpty else { completionLabel.isHidden = true; return }
        let caret = textField.caretRect(for: textField.endOfDocument)
        let size = completionLabel.sizeThatFits(CGSize(width: 1000, height: textField.bounds.height))
        let lineHeight = ceil(Self.fieldFont.lineHeight)
        let room = textField.bounds.width - 28
        // Typed text scrolled past the field's width: no room to show the rest.
        completionLabel.isHidden = caret.maxX + 8 > room
        completionLabel.frame = CGRect(x: caret.minX, y: (textField.bounds.height - lineHeight) / 2 - 1,
                                       width: min(size.width + 1, max(0, room - caret.minX)), height: lineHeight + 2)
    }

    nonisolated static func completion(for typed: String, url: URL, page: Bool = false) -> String? {
        let lower = typed.lowercased()
        guard !lower.contains(" "), let host = url.host?.lowercased() else { return nil }
        var candidates = [host]
        if host.hasPrefix("www.") { candidates.append(String(host.dropFirst(4))) }
        var path = url.path == "/" ? "" : url.path
        if page, let query = url.query { path += "?" + query }
        for candidate in candidates {
            let full = candidate + path
            if full.hasPrefix(lower), full.count > lower.count {
                // Complete to the end of the host only, unless the user is typing the path or
                // the page itself is what they pick after this text.
                let target = page || lower.count >= candidate.count ? full : candidate
                guard target.count > lower.count else { continue }
                return String(target.dropFirst(lower.count))
            }
        }
        return nil
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        isEditing = true
        textField.text = fullURL
        typed = fullURL
        allowCompletion = false
        clearCompletion()
        textField.tintColor = accent
        // The whole address selected, so typing replaces it (set as a range: no handles).
        DispatchQueue.main.async {
            guard textField.isFirstResponder else { return }
            textField.selectedTextRange = textField.textRange(from: textField.beginningOfDocument, to: textField.endOfDocument)
        }
        onBeginEditing?()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        isEditing = false
        textField.isUserInteractionEnabled = false
        clearCompletion()
        textField.text = fullURL
        onEndEditing?()
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        // Delete with a completion showing removes the completion only (Safari).
        if string.isEmpty, !completionSuffix.isEmpty, range.location + range.length == (textField.text ?? "").utf16.count {
            allowCompletion = false
            clearCompletion()
            return false
        }
        return true
    }

    func textFieldDidChangeSelection(_ textField: UITextField) {
        // Moving the caret into the text accepts the completion as typed text.
        guard !completionSuffix.isEmpty, let range = textField.selectedTextRange,
              textField.offset(from: range.end, to: textField.endOfDocument) > 0 else { return }
        let text = completedText
        clearCompletion()
        textField.text = text
        typed = text
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let text = completedText
        let url = completionURL
        textField.resignFirstResponder()
        onSubmit?(text, url)
        return false
    }

    func textFieldShouldClear(_ textField: UITextField) -> Bool {
        typed = ""
        allowCompletion = false
        clearCompletion()
        DispatchQueue.main.async { [weak self] in self?.onTextChange?("") }
        return true
    }

    // MARK: Context menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !isEditing, !isCollapsed, let menu = contextMenu?() else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height / 2)
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: self, parameters: parameters)
    }

    // MARK: Accessibility

    override var accessibilityElements: [Any]? {
        get {
            if isEditing { return [textField] }
            let site = siteElement
            site.accessibilityLabel = "Address"
            site.accessibilityValue = [insecureView.isHidden ? nil : "Not Secure", hostLabel.text].compactMap { $0 }.joined(separator: ", ")
            site.accessibilityHint = isCollapsed ? "Shows the toolbar" : "Edits the address"
            site.accessibilityTraits = .button
            site.accessibilityFrameInContainerSpace = isCollapsed ? bounds
                : CGRect(x: menuButton.frame.maxX, y: 0, width: max(1, reloadButton.frame.minX - menuButton.frame.maxX), height: bounds.height)
            site.accessibilityIdentifier = "addressPill"
            var elements: [Any] = []
            if !isCollapsed { elements.append(menuButton) }
            elements.append(site)
            if !isCollapsed, !isBlank { elements.append(reloadButton) }
            return elements
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        onTap?()
        return true
    }
}
