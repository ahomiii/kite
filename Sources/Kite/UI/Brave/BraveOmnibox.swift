import AppKit

/// The location bar. Brave (spec §2.3): 32 pt, radius 8, site-info chip at the
/// left, URL text (host emphasized, scheme hidden), page actions at the right.
/// No Shields button (Kite's ad blocker works silently; its per-site switch is
/// in site info and Settings). Focus turns it white with a 2 pt accent ring
/// and opens the dropdown. Internal pages read kite://.
@MainActor
final class BraveOmnibox: NSView, NSTextFieldDelegate {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    unowned let chrome: BraveChrome
    private var controller: BrowserWindowController { chrome.controller }
    var palette: BravePalette { didSet { applyPalette() } }

    let field = BraveOmniboxField()
    let siteInfo: BraveButton
    private let ring = CAShapeLayer()
    private let siteImage = CALayer()
    private let popup: BraveOmniboxPopup
    private let engine = SuggestionEngine()

    private(set) var isFocused = false
    private var hovered = false
    /// What the user typed (without inline completion).
    private(set) var userText = ""
    /// Set by delete commands for the edit they cause (reset after the event):
    /// deleting never inline-completes.
    private var suppressAutocomplete = false
    private var edited = false
    private(set) var suggestions: [Suggestion] = []
    private var tab: Tab?
    /// Increases with every edit; staged results only apply to the edit that asked for them.
    private var editGeneration = 0
    /// The inline completion in the field: applied at most once per edit, over
    /// exactly what was typed. `text` is what the field shows, `target` where
    /// Return goes (what is shown: a host completion goes to the host's root).
    private struct InlineCompletion {
        let text: String
        let target: URL
        let row: Suggestion
    }
    private var inline: InlineCompletion?
    /// App deactivation / window resigning key close the dropdown.
    private var popupObservers: [NSObjectProtocol] = []
    /// Field width the unfocused text was elided for.
    private var textWidth: CGFloat = 0
    private var radius: CGFloat { palette.style.omniboxRadius }

    /// Extra page-action view (e.g. the password manager's key), shown inside
    /// the omnibox at its trailing edge.
    var accessory: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let accessory { addSubview(accessory) }
            needsLayout = true
        }
    }

    init(chrome: BraveChrome) {
        self.chrome = chrome
        palette = chrome.palette
        siteInfo = BraveButton(icon: .tune, iconSize: 16, palette: chrome.palette, label: "View site information")
        popup = BraveOmniboxPopup(palette: chrome.palette)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
        wantsLayer = true
        // The 2 pt focus ring straddles the edge (1 pt outside, measured): don't clip it.
        clipsToBounds = false
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = chrome.palette.style.omniboxRadius
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.shadowRadius = 4
        layer?.shadowOpacity = 0
        layer?.shadowColor = NSColor.black.cgColor

        siteInfo.cornerRadius = 6
        siteInfo.hoverColor = \.buttonHover
        siteInfo.iconColor = \.omniboxIcon
        siteInfo.onClick = { [weak self] _ in
            guard let self, let tab = self.controller.model.selectedTab else { return }
            BravePanels.showSiteInfo(for: tab, controller: self.controller, anchor: self.siteInfo)
        }
        siteImage.contentsGravity = .resizeAspect
        siteImage.isHidden = true
        siteInfo.layer?.addSublayer(siteImage)
        addSubview(siteInfo)


        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.textFont
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.usesSingleLineMode = true
        field.delegate = self
        field.onFocus = { [weak self] in self?.setFocused(true) }
        field.onBlur = { [weak self] in self?.setFocused(false) }
        field.isEditingState = { [weak self] in self?.isFocused ?? false }
        field.setAccessibilityLabel("Address and search bar")
        addSubview(field)

        ring.fillColor = nil
        ring.lineWidth = 2
        ring.isHidden = true
        layer?.addSublayer(ring)

        popup.onActivate = { [weak self] index, event in self?.activate(index: index, newTab: Self.wantsNewTab(event)) }
        popup.onTopAreaMouseDown = { [weak self] event in self?.forwardToField(event) }
        registerForDraggedTypes([.URL, .string])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func applyPalette() {
        siteInfo.palette = palette
        popup.palette = palette
        needsDisplay = true
        updateText()
    }

    override func updateLayer() {
        layer?.masksToBounds = false
        // Brave lifts the field with a shadow on hover.
        layer?.backgroundColor = (isFocused ? palette.omniboxFocused : palette.omnibox).cgColor
        ring.strokeColor = palette.focusRing.cgColor
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.shadowOpacity = hovered && !isFocused ? (dark ? 0.4 : 0.07) * 2 : 0
        field.textColor = palette.omniboxText
    }

    override func viewDidChangeEffectiveAppearance() {
        needsDisplay = true
        updateText()
    }

    override func layout() {
        super.layout()
        let midY = (bounds.height / 2).rounded()
        siteInfo.frame = NSRect(x: 2, y: midY - 14, width: 28, height: 28)
        siteImage.frame = CGRect(x: 6, y: 6, width: 16, height: 16)
        var textRight = bounds.width - 8
        if let accessory {
            // Page actions: 28 pt hit boxes flush to the trailing edge (2 pt in, like the site-info chip).
            let size = accessory.frame.size == .zero ? NSSize(width: 28, height: 28) : accessory.frame.size
            accessory.frame = NSRect(x: bounds.width - 2 - size.width, y: ((bounds.height - size.height) / 2).rounded(),
                                     width: size.width, height: size.height)
            textRight = accessory.frame.minX - 4
        }
        // Text baseline 1 pt above the centered field (measured: URL ink at y 10–23.5 of the 32 pt box).
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: 36, y: ((bounds.height - fieldHeight) / 2).rounded() - 1, width: max(0, textRight - 36),
                             height: fieldHeight)
        withoutAnimation {
            ring.frame = bounds
            ring.path = CGPath(roundedRect: bounds.insetBy(dx: 0, dy: 0), cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        if popup.isVisible { positionPopup() }
        // A long host is elided for the field's width.
        if !isFocused, field.bounds.width != textWidth { updateText() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        // Clicks in the padding focus the field.
        focus()
    }

    // MARK: Tab state

    /// Shows `tab`'s URL and security state. While the user is editing the text
    /// stays, unless another tab was selected: edits are per tab, so a second
    /// New Tab Page starts empty instead of inheriting the first one's text.
    func show(_ tab: Tab?) {
        let switched = tab !== self.tab
        self.tab = tab
        if isFocused && switched { restartEditing() }
        updateSiteIcon()
        if !isFocused { updateText() }
    }

    private func updateSiteIcon() {
        var image: NSImage?
        let icon: BraveIcons.Name
        var label = "View site information"
        if isFocused && edited, let first = suggestions.first, !(field.currentEditor()?.string.isEmpty ?? true) {
            // While editing, the icon shows the default match's kind (Chromium).
            icon = first.kind == .search ? .search : .globe
        } else if isFocused && (field.currentEditor()?.string.isEmpty ?? true) || tab?.displayURL == nil {
            if isFocused, let searchIcon = FaviconStore.shared.cachedIcon(for: Preferences.shared.searchEngine.searchURL("")) {
                image = searchIcon
            }
            icon = .search
        } else if let tab {
            // The page on screen decides: https alone isn't "secure" (Brave's states).
            switch tab.security {
            case .secure: icon = .tune
            case .mixedContent: icon = .infoOutline; label = "Your connection to this site is not fully secure"
            case .insecure: icon = .infoFilled; label = "Your connection to this site is not secure"
            case .internalPage: icon = .kiteMark
            case .file: icon = .infoFilled
            case .none:
                let scheme = tab.displayURL?.scheme
                icon = scheme == InternalPages.scheme ? .kiteMark : scheme == "https" ? .tune : .infoFilled
            }
        } else {
            icon = .search
        }
        siteInfo.setIcon(icon, size: 16)
        siteInfo.setAccessibilityLabel(label)
        withoutAnimation {
            siteImage.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            siteImage.isHidden = image == nil
            siteInfo.iconLayer.isHidden = image != nil
        }
    }

    /// The URL as Brave shows it: no scheme, credentials or www., host in primary
    /// color and the rest in secondary. Internal pages read as kite://.
    /// `hostLength` is in UTF-16 units.
    private func displayString(for url: URL) -> (String, Int)? {
        if url.scheme == InternalPages.scheme { let text = "\(InternalPages.scheme)://\(url.host ?? "")"; return (text, (text as NSString).length) }
        if url.scheme == "about" || url.scheme == "data" || url.scheme == "file" {
            let text = URLDisplay.editString(url)
            return (text, (text as NSString).length)
        }
        let parts = URLDisplay.parts(url)
        return (parts.text, parts.hostLength)
    }

    static let textFont = NSFont.systemFont(ofSize: 14)
    /// Chromium shapes the URL without the system font's 14 pt tracking: its text
    /// runs ~4 % wider than AppKit's default (measured 176.5 vs 169 pt for the same URL).
    static let textKern: CGFloat = 0.28

    private func updateText() {
        guard !isFocused else { return }
        textWidth = field.bounds.width
        guard let url = tab?.displayURL, var (text, hostLength) = displayString(for: url) else {
            field.stringValue = ""
            return
        }
        // A host too long for the field is elided from the left, keeping the
        // registrable domain in view (the path, which would follow, is dropped).
        let available = field.bounds.width - 6
        if hostLength > 0, available > 0 {
            let host = (text as NSString).substring(to: hostLength)
            if (host as NSString).size(withAttributes: [.font: Self.textFont]).width > available {
                text = URLDisplay.elideHost(host, font: Self.textFont, width: available)
                hostLength = (text as NSString).length
            }
        }
        // Chromium emphasizes the host alone: a port is dimmed with the path.
        if url.port != nil, hostLength > 0, hostLength <= (text as NSString).length {
            let host = (text as NSString).substring(to: hostLength)
            let colon = (host as NSString).range(of: ":", options: .backwards)
            let bracket = (host as NSString).range(of: "]", options: .backwards)
            if colon.location != NSNotFound, bracket.location == NSNotFound || colon.location > bracket.location {
                hostLength = colon.location
            }
        }
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: Self.textFont,
            .kern: Self.textKern,
            .foregroundColor: palette.omniboxPath,
        ])
        attributed.addAttribute(.foregroundColor, value: palette.omniboxText,
                                range: NSRange(location: 0, length: min(hostLength, (text as NSString).length)))
        field.attributedStringValue = attributed
    }

    /// Unfocused text (for tests and accessibility).
    var displayedText: String { field.stringValue }

    /// Full URL for editing (what ⌘L selects).
    private var editText: String {
        guard let url = tab?.displayURL else { return "" }
        if url.scheme == InternalPages.scheme { return "\(InternalPages.scheme)://\(url.host ?? "")" }
        return URLDisplay.editString(url)
    }

    // MARK: Focus

    func focus() {
        guard let window else { return }
        if window.firstResponder !== field.currentEditor() || !isFocused {
            window.makeFirstResponder(field)
        }
        field.currentEditor()?.selectAll(nil)
    }

    private func setFocused(_ focused: Bool) {
        guard focused != isFocused else { return }
        isFocused = focused
        edited = false
        suggestions = []
        inline = nil
        editGeneration += 1
        if focused {
            field.stringValue = editText
            field.textColor = palette.omniboxText
            userText = field.stringValue
            field.currentEditor()?.selectAll(nil)
            SuggestionEngine.barOpened(in: controller.model)
        } else {
            hidePopup()
            updateText()
            SearchPredictor.barClosed(in: controller.model)
        }
        ring.isHidden = !focused
        updateSiteIcon()
        needsDisplay = true
    }

    /// Another tab was selected while editing: start over with its URL.
    private func restartEditing() {
        SearchPredictor.barClosed(in: controller.model)
        hidePopup()
        editGeneration += 1
        inline = nil
        suggestions = []
        edited = false
        field.stringValue = editText
        field.textColor = palette.omniboxText
        userText = field.stringValue
        if let editor = field.currentEditor() as? NSTextView { BraveOmniboxField.applyKern(to: editor) }
        field.currentEditor()?.selectAll(nil)
    }

    /// Esc: revert to the page URL; a second Esc gives focus back to the page.
    private func revert() {
        if popup.isVisible || field.stringValue != editText {
            SearchPredictor.barClosed(in: controller.model)
            hidePopup()
            editGeneration += 1
            inline = nil
            field.stringValue = editText
            userText = editText
            edited = false
            updateSiteIcon()
            if let editor = field.currentEditor() as? NSTextView { BraveOmniboxField.applyKern(to: editor) }
            field.currentEditor()?.selectAll(nil)
        } else if let webView = controller.model.selectedTab?.webView {
            window?.makeFirstResponder(webView)
        }
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let editor = field.currentEditor() as? NSTextView else { return }
        BraveOmniboxField.applyKern(to: editor)
        let text = editor.string
        let complete = Self.shouldInlineComplete(text: text, previous: userText,
                                                 suppressed: suppressAutocomplete || editor.hasMarkedText(),
                                                 event: NSApp.currentEvent)
        textChanged(text, complete: complete)
    }

    /// True only when the edit is forward typing (not delete, paste, cut, or IME composition).
    static func shouldInlineComplete(text: String, previous: String, suppressed: Bool, event: NSEvent?) -> Bool {
        guard !suppressed, !text.isEmpty else { return false }
        if let event {
            switch event.type {
            case .keyDown:
                if !event.modifierFlags.intersection([.command, .control]).isEmpty { return false }
                return text.count == 1 || (text.count == previous.count + 1 && text.hasPrefix(previous))
            case .leftMouseUp, .rightMouseUp, .otherMouseUp, .leftMouseDown, .rightMouseDown:
                return false
            default:
                break
            }
        }
        return text.count == 1 || (text.count > previous.count && text.hasPrefix(previous))
    }

    /// Starts a new edit of `typed` (no inline completion yet) and returns its generation.
    @discardableResult
    func beginEdit(_ typed: String) -> Int {
        userText = typed
        edited = true
        editGeneration += 1
        inline = nil
        return editGeneration
    }

    private func textChanged(_ typed: String, complete: Bool) {
        let generation = beginEdit(typed)
        engine.query(typed, model: controller.model, includeTabs: false) { [weak self] results in
            self?.apply(results, typed: typed, generation: generation, complete: complete)
        }
    }

    /// One stage of results (local first, then history, then the network) for
    /// the edit `generation`. The first stage with a match inline-completes, if
    /// the field still holds exactly what was typed; later stages keep that
    /// completion as the default row and never touch the text again.
    func apply(_ results: [Suggestion], typed: String, generation: Int, complete: Bool) {
        guard isFocused, generation == editGeneration, userText == typed else { return }
        var rows = results
        if complete, inline == nil, let editor = field.currentEditor() as? NSTextView,
           editor.string == typed, !editor.hasMarkedText(),
           NSMaxRange(editor.selectedRange()) == (editor.string as NSString).length,
           let match = Self.inlineCompletion(for: typed, in: results) {
            let remainder = String(match.text.dropFirst(typed.count))
            let full = typed + remainder
            editor.string = full
            editor.setSelectedRange(NSRange(location: (typed as NSString).length, length: (remainder as NSString).length))
            inline = InlineCompletion(text: full, target: match.target, row: match.row)
        }
        // The inline-completed match is the default (first, selected) row, like Chromium.
        if let inline {
            rows.removeAll { $0.kind == .history && ($0.url == inline.target || $0.url == inline.row.url) }
            rows.insert(inline.row, at: 0)
        }
        suggestions = rows
        updateSiteIcon()
        if rows.isEmpty { hidePopup() } else { showPopup() }
        SearchPredictor.barChanged(rows, typed: typed, in: controller.model)
    }

    /// Where Return goes for the inline completion on screen (nil: none).
    var inlineTarget: URL? { inline?.target }
    var isAutocompleteSuppressed: Bool { suppressAutocomplete }

    /// Chrome's inline autocomplete from history: what the completed text shows is
    /// exactly where it navigates. Preference: a visited host root starting with
    /// the typed text; else a host starting with it (completes the host, goes to
    /// its root); else a full URL when the typed text already reaches its path.
    static func inlineCompletion(for typed: String, in results: [Suggestion]) -> (text: String, target: URL, row: Suggestion)? {
        guard !typed.isEmpty, !typed.contains(" ") else { return nil }
        let lower = typed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return nil }
        let history = results.compactMap { row -> (Suggestion, URL)? in
            guard row.kind == .history, let url = row.url, let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host != nil else { return nil }
            return (row, url)
        }
        func shown(_ url: URL, hostOnly: Bool) -> String {
            let parts = URLDisplay.parts(url)
            var text = hostOnly ? (parts.text as NSString).substring(to: parts.hostLength) : parts.text
            if lower.hasPrefix("www."), url.host?.lowercased().hasPrefix("www.") == true { text = "www." + text }
            return text
        }
        func completes(_ text: String) -> Bool { text.count > lower.count && text.lowercased().hasPrefix(lower) }
        // Typed a whole visited host: nothing to add.
        if history.contains(where: { shown($0.1, hostOnly: true).lowercased() == lower }) { return nil }
        // The page the user opened most often after this prefix (SuggestionRanking puts it
        // first), when picked often enough to be meant: completed to its full address.
        if let top = history.first, top.0.picks >= pickedCompletionMinimum, completes(shown(top.1, hostOnly: false)) {
            return (shown(top.1, hostOnly: false), top.1, top.0)
        }
        for (row, url) in history where isHostRoot(url) && completes(shown(url, hostOnly: false)) {
            return (shown(url, hostOnly: false), url, row)
        }
        for (_, url) in history {
            let host = shown(url, hostOnly: true)
            guard completes(host), let root = hostRoot(of: url) else { continue }
            return (host, root, Suggestion(kind: .history, title: host, subtitle: SuggestionEngine.display(root), url: root))
        }
        for (row, url) in history where completes(shown(url, hostOnly: false)) {
            return (shown(url, hostOnly: false), url, row)
        }
        return nil
    }

    /// Decayed picks after the typed prefix that make the top row the inline completion
    /// (two recent picks; one pick counts 1 and halves every 30 days).
    static let pickedCompletionMinimum: Float = 1.5

    private static func isHostRoot(_ url: URL) -> Bool {
        (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
    }

    /// scheme://host[:port]/ of `url` (no credentials).
    static func hostRoot(of url: URL) -> URL? {
        guard let source = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var components = URLComponents()
        components.scheme = source.scheme
        components.percentEncodedHost = source.percentEncodedHost
        components.port = source.port
        components.path = "/"
        return components.url
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            activate(index: popup.isVisible ? popup.selectedIndex : 0, newTab: Self.wantsNewTab(NSApp.currentEvent))
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            revert()
            return true
        case #selector(NSResponder.moveDown(_:)):
            // The dropdown shows at most 10 rows: ↓ never selects a row that isn't on screen
            // (Return would open a suggestion the user can't see).
            if popup.isVisible { select(min(popup.selectedIndex + 1, min(suggestions.count, popup.count) - 1)) }
            return true
        case #selector(NSResponder.moveUp(_:)):
            if popup.isVisible { select(max(popup.selectedIndex - 1, 0)) }
            return true
        case #selector(NSResponder.deleteBackward(_:)):
            suppressForThisEdit()
            // With an inline completion selected, the first ⌫ only removes the completion.
            let selection = textView.selectedRange()
            if inline != nil, selection.length > 0, selection.location == (userText as NSString).length,
               textView.string.lowercased().hasPrefix(userText.lowercased()) {
                textView.string = userText
                textView.setSelectedRange(NSRange(location: (userText as NSString).length, length: 0))
                // Programmatic edits aren't reported by the field editor: start the new
                // (completion-free) edit here so rows and Return match the text.
                textChanged(userText, complete: false)
                return true
            }
            return false
        case #selector(NSResponder.deleteForward(_:)):
            // ⇧⌫ / fn⌫ on a selected history suggestion removes it from history.
            if popup.isVisible, popup.selectedIndex > 0, popup.selectedIndex < suggestions.count,
               suggestions[popup.selectedIndex].kind == .history, !suggestions[popup.selectedIndex].isBookmark,
               let url = suggestions[popup.selectedIndex].url {
                HistoryStore.shared.delete(url: url.absoluteString)
                suggestions.remove(at: popup.selectedIndex)
                popup.show(suggestions, selected: min(popup.selectedIndex, suggestions.count - 1))
                return true
            }
            suppressForThisEdit()
            return false
        case #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteToBeginningOfLine(_:)):
            suppressForThisEdit()
            return false
        default:
            return false
        }
    }

    /// A delete command: the text change it causes (this event) gets no inline
    /// completion; the flag never outlives the event, so the next typed key completes again.
    private func suppressForThisEdit() {
        suppressAutocomplete = true
        DispatchQueue.main.async { [weak self] in self?.suppressAutocomplete = false }
    }

    private static func wantsNewTab(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command)
    }

    private func select(_ index: Int) {
        guard index >= 0, index < suggestions.count else { return }
        // A late history/network stage must not move Return back to row zero.
        if index != popup.selectedIndex {
            editGeneration += 1
            engine.cancel()
        }
        popup.select(index)
        // Arrowing through rows previews them in the field (row 0 is what was typed),
        // but never over text an input method is still composing.
        guard let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
        let suggestion = suggestions[index]
        if index == 0, let inline {
            editor.string = inline.text
            editor.setSelectedRange(NSRange(location: (userText as NSString).length,
                                            length: max(0, (inline.text as NSString).length - (userText as NSString).length)))
            return
        }
        let text: String
        if index == 0 { text = userText } else if suggestion.kind == .search { text = suggestion.title } else {
            text = suggestion.url.map(URLDisplay.editString) ?? suggestion.title
        }
        editor.string = text
        editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    private func activate(index: Int, newTab: Bool) {
        let text = field.currentEditor()?.string ?? field.stringValue
        hidePopup()
        let row = suggestions.indices.contains(index) ? suggestions[index] : nil
        SearchPredictor.barCommitted(row, in: controller.model)
        if index == 0, let inline, text.lowercased() == inline.text.lowercased() {
            // The inline-autocompleted default match: exactly what the field shows.
            controller.open(inline.target, newTab: newTab)
        } else if index > 0, let row, let url = row.url {
            if let target = row.tab, row.kind == .openTab {
                controller.model.select(target)
            } else {
                controller.open(url, newTab: newTab)
            }
        } else if index > 0, let row, row.kind == .search {
            controller.navigate(row.title, newTab: newTab)
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            controller.navigate(trimmed, newTab: newTab)
        }
        // Focus moves to the page; show the (new) URL.
        if isFocused, let webView = controller.model.selectedTab?.webView { window?.makeFirstResponder(webView) }
        if isFocused { window?.makeFirstResponder(nil) }
        show(controller.model.selectedTab)
    }

    /// Return in the field (for tests): what activating the default row opens.
    func activateDefault() { activate(index: 0, newTab: false) }

    #if DEBUG
    var testSelectedIndex: Int { popup.selectedIndex }
    func testHoverPopupRow(_ index: Int) { popup.testHoverRow(index) }
    #endif

    // MARK: Popup

    var isPopupVisible: Bool { popup.isVisible }

    private func showPopup() {
        guard let window else { return }
        popup.show(suggestions, selected: 0)
        positionPopup()
        if !popup.isVisible {
            window.addChildWindow(popup, ordered: .above)
            observePopupDismissal(in: window)
            popupVisibilityChanged()
        }
    }

    /// The dropdown is a high-level panel: it must not stay above other apps or
    /// windows when Kite deactivates or this window stops being key.
    private func observePopupDismissal(in window: NSWindow) {
        removePopupObservers()
        let center = NotificationCenter.default
        let hide: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.hidePopup() } }
        popupObservers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: hide),
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: hide),
        ]
    }

    private func removePopupObservers() {
        popupObservers.forEach(NotificationCenter.default.removeObserver)
        popupObservers.removeAll()
    }

    /// The card wraps the omnibox: same width, top edge = omnibox top.
    private func positionPopup() {
        guard let window else { return }
        let screenRect = window.convertToScreen(convert(bounds, to: nil))
        popup.topHeight = bounds.height
        let target = popup.frame(wrapping: screenRect)
        if popup.frame != target { popup.setFrame(target, display: true) }
    }

    func hidePopup() {
        engine.cancel()
        removePopupObservers()
        guard popup.isVisible else { return }
        popup.parent?.removeChildWindow(popup)
        popup.orderOut(nil)
        popupVisibilityChanged()
    }

    /// While the dropdown is attached the omnibox becomes the card's top: no
    /// ring, square bottom corners, popup background (Chromium refresh).
    private func popupVisibilityChanged() {
        let open = popup.isVisible
        withoutAnimation {
            ring.isHidden = !isFocused || open
            layer?.maskedCorners = open ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        }
        needsDisplay = true
    }

    /// Clicks on the omnibox part of the card reach the field.
    private func forwardToField(_ event: NSEvent) {
        guard let window, let popupWindow = event.window else { return }
        let screen = popupWindow.convertPoint(toScreen: event.locationInWindow)
        let point = window.convertPoint(fromScreen: screen)
        guard let forwarded = NSEvent.mouseEvent(with: event.type, location: point, modifierFlags: event.modifierFlags,
                                                 timestamp: event.timestamp, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: event.eventNumber, clickCount: event.clickCount,
                                                 pressure: event.pressure) else { return }
        window.sendEvent(forwarded)
    }

    // MARK: Drop text/URL to navigate

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        // A drag from a web page only opens web pages (URLDrop).
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: nil) {
            guard let url = URLDrop.url(from: sender) else { return false }
            controller.open(url)
        } else if let text = pasteboard.string(forType: .string) {
            let url = URLFixup.navigationURL(for: text)
            guard URLDrop.allows(url, from: sender) else { return false }
            controller.open(url)
        } else { return false }
        return true
    }
}

/// The address field: first click selects everything (Brave/Chrome), and it
/// reports focus changes to the omnibox.
final class BraveOmniboxField: NSTextField, SelectsAllOnFocusClick {
    var onFocus: (() -> Void)?
    var onBlur: (() -> Void)?
    /// Whether the omnibox shows its editing state (BraveOmnibox.isFocused).
    var isEditingState: (() -> Bool)?

    override var mouseDownCanMoveWindow: Bool { false }
    /// The click that brings the window back focuses the field and selects the URL (FocusClick).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentType = .addressField   // no one-time-code AutoFill prep on every focus (CommandBar.swift)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            FocusClick.noteFocus()
            onFocus?()
            if let editor = currentEditor() as? NSTextView { Self.applyKern(to: editor) }
        }
        return result
    }

    /// The field editor spaces text like the unfocused URL (`BraveOmnibox.textKern`).
    static func applyKern(to editor: NSTextView) {
        editor.typingAttributes[.kern] = BraveOmnibox.textKern
        guard !editor.hasMarkedText(), let storage = editor.textStorage, storage.length > 0 else { return }
        storage.addAttribute(.kern, value: BraveOmnibox.textKern, range: NSRange(location: 0, length: storage.length))
    }

    /// Chrome/Brave: a click that focuses the omnibox selects the whole URL, also
    /// when its field editor survived (focus left for the page, another window or
    /// app); only a click while already editing places the caret or drags a selection.
    override func mouseDown(with event: NSEvent) {
        let editing = currentEditor() != nil && window?.firstResponder === currentEditor() && isEditingState?() == true
        if !editing || FocusClick.isFocusing(event) || FocusClick.isActivating(event, in: window) {
            if currentEditor() == nil || window?.firstResponder !== currentEditor() { window?.makeFirstResponder(self) }
            if isEditingState?() == false { onFocus?() }
            currentEditor()?.selectAll(nil)
            return
        }
        super.mouseDown(with: event)
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onBlur?()
    }
}
