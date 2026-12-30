import AppKit

/// What the command bar does with the pick.
enum CommandBarMode {
    /// A new tab (Arc's ⌘T, ⌘K everywhere): URL/search opens a tab, an open
    /// tab switches to it, a command runs.
    case newTab
    /// The current tab (Arc's ⌘L): pre-filled with its URL; Return without edits reloads.
    case currentTab
    /// The pick opens beside the current tab (Add Split View, ⌃⇧=).
    case split
}

extension BrowserWindowController {
    var commandBarView: CommandBar? { commandBar }

    /// Opens the command bar over the window (every preset). The chrome may
    /// hang it from a view (`commandBarAnchor`) and tint it (`sharedStyle`).
    func showCommandBar(_ mode: CommandBarMode) {
        dismissCommandBar(restoreFocus: false, animated: false)
        guard let host = window?.contentView else { return }
        let bar: CommandBar
        if let spare = spareCommandBar, spare.superview === host {
            bar = spare
            spareCommandBar = nil
            bar.unpark(style: chrome?.sharedStyle ?? .neutral)
        } else {
            bar = CommandBar(controller: self)
            bar.autoresizingMask = [.width, .height]
        }
        if bar.frame != host.bounds { bar.frame = host.bounds }
        if host.subviews.last !== bar { host.addSubview(bar) }
        commandBar = bar
        bar.present(mode: mode, anchor: chrome?.commandBarAnchor(for: mode))
        chrome?.sharedFeaturesDidChange(.commandBar)
    }

    /// Closes the command bar: gone from the controller at once, then it fades
    /// out (no clicks or keys reach it meanwhile).
    func dismissCommandBar(restoreFocus: Bool = true, animated: Bool = true) {
        guard let bar = commandBar else { return }
        commandBar = nil
        if restoreFocus {
            restoreWebFocus()
        } else if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: bar) {
            window.makeFirstResponder(nil)
        }
        bar.dismiss(animated: animated && !isClosing)
        chrome?.sharedFeaturesDidChange(.commandBar)
    }

    /// A closed command bar stays in the window, hidden: most of what opening one costs is
    /// making, laying out and drawing its text fields, and the next one shows nearly the same.
    /// One per chrome (its rows have the chrome's style). False: the bar has to go.
    fileprivate func keepCommandBar(_ bar: CommandBar, of owner: AnyObject?) -> Bool {
        guard spareCommandBar == nil, commandBar !== bar, !isClosing, let chrome, owner === chrome else { return false }
        bar.park()
        spareCommandBar = bar
        return true
    }

    /// The chrome is going, or the window closes.
    func dropSpareCommandBar() {
        spareCommandBar?.removeFromSuperview()
        spareCommandBar = nil
    }

    /// Selects a tab from a shared overlay and gives its page the focus.
    func activate(_ tab: Tab) {
        // The overlay may still show a tab that closed while it was open.
        guard model.contains(tab) else { return }
        chrome?.willActivateTab(tab)
        model.select(tab)
        if let webView = tab.webView, webView.window != nil { window?.makeFirstResponder(webView) }
    }
}

/// The command bar: a floating panel over the dimmed page. Rows come from
/// `SuggestionEngine` (search, URL, history, "Switch to Tab") plus Kite's
/// commands (`BrowserWindowController.commandSuggestions`).
final class CommandBar: FlippedLayerView, NSTextFieldDelegate {
    unowned let controller: BrowserWindowController
    private(set) var mode: CommandBarMode = .newTab
    private var style: SharedStyle
    /// The chrome it was made for.
    private weak var owner: AnyObject?
    private let scrim: PeekScrim
    private let panel: FloatingPanel
    private let field = CommandField()
    private let icon = SymbolLayer()
    private let hairline = CALayer()
    private var rows: [CommandRow] = []
    private(set) var suggestions: [Suggestion] = []
    private var candidates: [Suggestion] = []
    private var selectedIndex = 0
    private let engine = SuggestionEngine()
    private var initialText = ""
    private var lastTyped = ""
    /// Current inline completion: `text` is what the field shows, `target` is the exact
    /// URL Enter navigates to, and `row` is placed at index 0 so the UI, preloader, and
    /// Return always agree.
    private struct InlineCompletion {
        let text: String
        let target: URL
        let row: Suggestion
    }
    private var inline: InlineCompletion?
    private var suppressAutocomplete = false
    private var editGeneration = 0
    private var commands: [Suggestion] = []
    /// The panel hangs from a view of the chrome (Arc's address pill).
    private(set) var anchorRect: NSRect?
    /// Fading out after `dismiss`: takes no clicks.
    private var isDismissing = false
    /// Whether the input field is currently composing IME marked text.
    var hasMarkedText: Bool { (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false }

    private var inputHeight: CGFloat { style.commandBarLook?.inputHeight ?? 52 }
    private var rowHeight: CGFloat { style.commandBarLook?.rowHeight ?? 40 }
    private let maxRows = 9

    init(controller: BrowserWindowController) {
        self.controller = controller
        style = controller.chrome?.sharedStyle ?? .neutral
        owner = controller.chrome
        scrim = PeekScrim()
        panel = FloatingPanel(style: style)
        super.init(frame: .zero)
        wantsLayer = true
        scrim.color = style.scrim
        scrim.onClick = { [unowned self] in self.controller.dismissCommandBar() }
        addSubview(scrim)
        addSubview(panel)
        panel.layer?.addSublayer(icon)
        hairline.actions = ["bounds": NSNull(), "position": NSNull()]
        panel.layer?.addSublayer(hairline)
        panel.onAppearance = { [unowned self] in
            self.hairline.backgroundColor = self.style.hairline.cgColor
            self.icon.tint = self.style.textSecondary.cgColor
        }
        field.delegate = self
        field.font = style.commandBarLook?.inputFont ?? .systemFont(ofSize: 18)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = style.textPrimary
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Command bar")
        panel.addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // While open, any click outside the floating panel hits the scrim or this
        // overlay and dismisses the command bar (even when the preset hides the dim scrim).
        guard !isDismissing else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { controller.dismissCommandBar() }
    override func rightMouseDown(with event: NSEvent) { controller.dismissCommandBar() }
    override func scrollWheel(with event: NSEvent) {}
    override func cancelOperation(_ sender: Any?) { controller.dismissCommandBar() }

    /// The page area in this view's coordinates.
    private var pageRect: NSRect {
        let web = controller.webContainer
        return web.window === window && web.superview != nil ? convert(web.bounds, from: web) : bounds
    }

    // MARK: Presenting

    func present(mode: CommandBarMode, anchor: NSView?) {
        self.mode = mode
        anchorRect = anchor.map { convert($0.bounds, from: $0) }
        let tab = controller.model.selectedTab
        let scale = window?.backingScaleFactor ?? 2
        if mode == .currentTab, let url = tab?.displayURL {
            initialText = URLDisplay.editString(url)
            if let favicon = tab?.favicon ?? FaviconStore.shared.cachedIcon(for: url) { icon.setImage(favicon) }
            else { icon.setSymbol("globe", size: 15, scale: scale) }
        } else {
            initialText = ""
            icon.setSymbol(mode == .split ? "rectangle.split.2x1" : "magnifyingglass", size: 15, weight: .medium, scale: scale)
        }
        field.placeholderAttributedString = NSAttributedString(
            string: mode == .split ? "Open in Split View…" : style.commandBarLook?.placeholder ?? "Search, enter URL, or type a command…",
            attributes: [.font: style.commandBarLook?.inputFont ?? NSFont.systemFont(ofSize: 18), .foregroundColor: style.placeholder])
        field.stringValue = initialText
        lastTyped = initialText
        inline = nil
        suppressAutocomplete = false
        editGeneration += 1
        selectedIndex = 0
        if initialText.isEmpty { showRecentTabs() } else { setSuggestions([]) }
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        SuggestionEngine.barOpened(in: controller.model)
        animateIn()
    }

    private func animateIn() {
        Motion.appear(scrim, duration: Motion.Duration.short)
        guard let layer = panel.layer else { return }
        // Grows out of the anchor (Arc's address pill) or in place, settling without overshoot.
        // Arc pops from 94% (its command bar is centred on the window, not anchored).
        let anchored = anchorRect != nil
        let from: CGFloat = style.commandBarLook != nil ? 0.94 : (anchored ? 0.97 : 0.96)
        Motion.appear(panel, from: Motion.scale(from, of: layer,
                                                dy: Motion.down(anchored ? -6 : 4, for: panel)))
    }

    /// Closed and kept for the next opening: hidden, with its rows as they are, but holding on to
    /// nothing of what it showed.
    fileprivate func park() {
        if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) { window.makeFirstResponder(nil) }
        isHidden = true
        Motion.reset(scrim)
        Motion.reset(panel)
        editGeneration += 1
        commands = []
        candidates = []
        suggestions = []
        inline = nil
        initialText = ""
        lastTyped = ""
        field.stringValue = ""
        rows.forEach { $0.park() }
    }

    /// Shown again. The rows' colors depend on the chrome alone; the panel's ground and
    /// appearance follow the page in front.
    fileprivate func unpark(style: SharedStyle) {
        self.style = style
        panel.style = style
        isDismissing = false
        isHidden = false
    }

    /// Fades out (or goes at once), then leaves the window or is kept, hidden.
    func dismiss(animated: Bool) {
        isDismissing = true
        engine.cancel()
        SearchPredictor.barClosed(in: controller.model)
        guard animated, window != nil, let layer = panel.layer else { leave(); return }
        Motion.disappear(scrim, duration: Motion.Duration.short)
        Motion.disappear(panel, to: Motion.scale(0.98, of: layer), duration: Motion.Duration.short) { [weak self] in
            self?.leave()
        }
    }

    private func leave() {
        guard superview != nil else { return }
        if (window?.windowController as? BrowserWindowController)?.keepCommandBar(self, of: owner) != true { removeFromSuperview() }
    }

    private func showRecentTabs() {
        guard mode != .currentTab else { setSuggestions([]); return }
        let model = controller.model
        let selected = model.selectedTab
        let recent = model.allTabs.filter { $0 !== selected && ($0.url != nil || $0.homeURL != nil) }
            .sorted { $0.lastActive > $1.lastActive }.prefix(5)
        setSuggestions(recent.map {
            Suggestion(kind: .openTab, title: $0.displayTitle, subtitle: mode == .split ? "Split" : "Switch to Tab",
                       url: $0.url ?? $0.homeURL, tab: $0)
        })
    }

    // MARK: Rows

    private var capacity: Int {
        let padding = (style.commandBarLook?.listPadding ?? 8) * 2
        let room = bounds.height - inputHeight - padding - 32
        return min(maxRows, max(1, Int(room / rowHeight)))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previous = capacity
        super.setFrameSize(newSize)
        if previous != capacity && !candidates.isEmpty { setSuggestions(candidates) }
    }

    private func setSuggestions(_ list: [Suggestion]) {
        candidates = Array(list.prefix(maxRows))
        suggestions = Array(candidates.prefix(capacity))
        selectedIndex = min(max(selectedIndex, 0), max(0, suggestions.count - 1))
        while rows.count < suggestions.count {
            let row = CommandRow(style: style)
            row.onClick = { [unowned self, unowned row] in
                if let index = self.rows.firstIndex(where: { $0 === row }) {
                    self.activate(index, newTab: NSEvent.modifierFlags.contains(.command))
                }
            }
            rows.append(row)
            panel.addSubview(row)
        }
        for (index, row) in rows.enumerated() {
            if index < suggestions.count {
                row.isHidden = false
                row.configure(suggestions[index], scale: window?.backingScaleFactor ?? 2)
                row.isSelectedRow = index == selectedIndex
            } else {
                row.isHidden = true
            }
        }
        needsLayout = true
    }

    private func select(_ index: Int) {
        guard suggestions.indices.contains(index), index != selectedIndex else { return }
        rows[selectedIndex].isSelectedRow = false
        selectedIndex = index
        rows[index].isSelectedRow = true
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let page = pageRect
        scrim.frame = page
        let look = style.commandBarLook
        scrim.isHidden = look?.dimsPage == false
        let count = suggestions.count
        let pad = look?.listPadding ?? 8
        let listHeight: CGFloat = count > 0 ? pad + CGFloat(count) * rowHeight + pad : 0
        let height = inputHeight + listHeight
        let width: CGFloat
        var origin: NSPoint
        if let anchor = anchorRect {
            if anchor.midX > bounds.midX {
                // Hung from a view on the right (a sidebar on the right): it grows leftwards.
                width = min(max(anchor.width + 300, 560), anchor.maxX - 16)
                origin = NSPoint(x: anchor.maxX + 6 - width, y: anchor.minY - 8)
            } else {
                width = min(max(anchor.width + 300, 560), bounds.width - anchor.minX - 16)
                origin = NSPoint(x: anchor.minX - 6, y: anchor.minY - 8)
            }
        } else if let look {
            let page = page.intersection(bounds).isEmpty ? bounds : page.intersection(bounds)
            // Centred on the page area (never over a sidebar beside it), a fixed width that
            // keeps 24 pt from the page's sides.
            width = max(0, min(look.width, page.width - 48))
            origin = NSPoint(x: round(page.midX - width / 2), y: max(16, round(page.midY - look.topFromCenter)))
        } else {
            width = min(640, max(320, page.width - 80))
            origin = NSPoint(x: round(page.midX - width / 2), y: round(bounds.height * 0.2))
        }
        origin.x = max(8, min(origin.x, bounds.width - width - 8))
        origin.y = max(8, min(origin.y, bounds.height - height - 8))
        panel.frame = NSRect(x: origin.x, y: origin.y, width: width, height: height)
        let iconX = (look?.iconCenterX ?? 27) - 9
        let textX = look?.textX ?? 48
        let hairlineInset = look?.hairlineInset ?? 0
        CATransaction.withoutAnimation {
            icon.frame = CGRect(x: iconX, y: (inputHeight - 18) / 2, width: 18, height: 18)
            hairline.frame = CGRect(x: hairlineInset, y: inputHeight, width: width - hairlineInset * 2,
                                    height: count > 0 ? (look == nil ? 1 : 0.5) : 0)
        }
        let fieldHeight: CGFloat = 24
        // The field's cell insets its text by 2 pt.
        field.frame = NSRect(x: textX - 2, y: (inputHeight - fieldHeight) / 2, width: width - textX - 16, height: fieldHeight)
        var y = inputHeight + pad
        let rowX = look?.rowInsetX ?? 8
        for row in rows where !row.isHidden {
            row.frame = NSRect(x: rowX, y: y, width: width - rowX * 2, height: rowHeight)
            y += rowHeight
        }
    }

    // MARK: Text field delegate

    func controlTextDidChange(_ obj: Notification) {
        let text = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        let complete = BraveOmnibox.shouldInlineComplete(text: text, previous: lastTyped,
                                                         suppressed: suppressAutocomplete || hasMarkedText,
                                                         event: NSApp.currentEvent)
        textChanged(text, complete: complete)
    }

    private func textChanged(_ text: String, complete: Bool) {
        lastTyped = text
        inline = nil
        selectedIndex = 0
        editGeneration += 1
        let generation = editGeneration
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            engine.cancel()
            commands = []
            showRecentTabs()
            SearchPredictor.barChanged([], typed: "", in: controller.model)   // nothing typed: no pending preload
            return
        }
        let isURL = URLFixup.url(from: text) != nil
        commands = (mode == .newTab && !isURL) ? controller.commandSuggestions(matching: text) : []
        // The first local result is delivered synchronously. Merge once per stage.
        engine.query(text, model: controller.model, includeTabs: true) { [weak self] list in
            guard let self, !self.isDismissing, self.editGeneration == generation, self.lastTyped == text else { return }
            let current = self.controller.model.selectedTab
            var list = list.filter { $0.kind != .openTab || $0.tab !== current }
            if complete, self.commands.isEmpty, self.inline == nil, !self.hasMarkedText,
               let match = BraveOmnibox.inlineCompletion(for: text, in: list) {
                self.applyCompletion(match, typed: text)
            }
            let openURLs = Set(list.filter { $0.kind == .openTab }.compactMap { $0.url?.absoluteString })
            list.removeAll { $0.kind == .history && openURLs.contains($0.url?.absoluteString ?? "") }
            if let inline = self.inline {
                list.removeAll { $0.kind == .history && ($0.url == inline.target || $0.url == inline.row.url) }
                if !list.isEmpty, list[0].kind == .search || list[0].kind == .url {
                    list[0] = inline.row
                } else {
                    list.insert(inline.row, at: 0)
                }
            }
            self.setSuggestions(self.merged(list))
            SearchPredictor.barChanged(self.suggestions, typed: text, in: self.controller.model)
        }
    }

    /// Commands that match well (title starts with the text) go first; others after the top web result.
    private func merged(_ list: [Suggestion]) -> [Suggestion] {
        guard !commands.isEmpty else { return list }
        let typed = lastTyped.trimmingCharacters(in: .whitespaces).lowercased()
        let strong = commands.filter { $0.title.lowercased().hasPrefix(typed) }
        let weak = commands.filter { !$0.title.lowercased().hasPrefix(typed) }
        return Array(strong.prefix(4)) + Array(list.prefix(1)) + Array(weak.prefix(2)) + Array(list.dropFirst())
    }

    private func applyCompletion(_ match: (text: String, target: URL, row: Suggestion), typed: String) {
        guard let editor = field.currentEditor() as? NSTextView,
              editor.string == typed, editor.selectedRange() == NSRange(location: (typed as NSString).length, length: 0) else { return }
        let full = typed + match.text.dropFirst(typed.count)
        inline = InlineCompletion(text: full, target: match.target, row: match.row)
        editor.string = full
        editor.setSelectedRange(NSRange(location: (typed as NSString).length,
                                        length: (full as NSString).length - (typed as NSString).length))
    }

    private func suppressForThisEdit() {
        suppressAutocomplete = true
        DispatchQueue.main.async { [weak self] in self?.suppressAutocomplete = false }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(moveDown(_:)):
            if suggestions.count > 1 { engine.cancel(); editGeneration += 1 }
            if !suggestions.isEmpty { select((selectedIndex + 1) % suggestions.count) }
            return true
        case #selector(moveUp(_:)):
            if suggestions.count > 1 { engine.cancel(); editGeneration += 1 }
            if !suggestions.isEmpty { select((selectedIndex - 1 + suggestions.count) % suggestions.count) }
            return true
        case #selector(insertNewline(_:)), #selector(insertLineBreak(_:)), Selector(("noop:")):
            if selector == Selector(("noop:")), NSApp.currentEvent?.keyCode != 36 { return false }
            commit(newTab: NSEvent.modifierFlags.contains(.command))
            return true
        case #selector(cancelOperation(_:)):
            controller.dismissCommandBar()
            return true
        case #selector(insertTab(_:)):
            if let active = inline {
                engine.cancel()
                textView.moveToEndOfLine(nil)
                lastTyped = active.text
                inline = nil
            }
            return true
        case #selector(NSResponder.deleteBackward(_:)):
            suppressForThisEdit()
            let selection = textView.selectedRange()
            if inline != nil, selection.length > 0, selection.location == (lastTyped as NSString).length,
               textView.string.lowercased().hasPrefix(lastTyped.lowercased()) {
                textView.string = lastTyped
                textView.setSelectedRange(NSRange(location: (lastTyped as NSString).length, length: 0))
                textChanged(lastTyped, complete: false)
                return true
            }
            return false
        case #selector(NSResponder.deleteForward(_:)), #selector(NSResponder.deleteWordBackward(_:)),
             #selector(NSResponder.deleteToBeginningOfLine(_:)):
            suppressForThisEdit()
            return false
        default:
            return false
        }
    }

    private func commit(newTab: Bool) {
        let raw = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // ⌘L, then Return without edits reloads.
        if mode == .currentTab, text == initialText, !text.isEmpty, !newTab {
            controller.dismissCommandBar()
            controller.model.selectedTab?.reload()
            return
        }
        // Row 0 with an active inline completion always opens the exact URL shown in the field.
        if selectedIndex == 0, let inline, text.lowercased() == inline.text.lowercased() {
            let openNew = newTab || mode == .newTab
            SearchPredictor.barCommitted(inline.row, in: controller.model)
            controller.dismissCommandBar(restoreFocus: false)
            if mode == .split { controller.splits.openBeside(inline.target); return }
            controller.open(inline.target, newTab: openNew)
            return
        }
        if suggestions.indices.contains(selectedIndex) {
            activate(selectedIndex, newTab: newTab)
        } else if !text.isEmpty {
            let openNew = newTab || mode == .newTab
            SearchPredictor.barCommitted(nil, in: controller.model)   // ends the typing session; the journal learns it was typed
            controller.dismissCommandBar()
            if mode == .split { controller.splits.openBeside(URLFixup.navigationURL(for: text)); return }
            controller.navigate(text, newTab: openNew)
        }
    }

    private func activate(_ index: Int, newTab: Bool) {
        guard suggestions.indices.contains(index) else { return }
        let suggestion = suggestions[index]
        let openNew = newTab || mode == .newTab
        SearchPredictor.barCommitted(suggestion, in: controller.model)
        controller.dismissCommandBar(restoreFocus: suggestion.kind == .command)
        if mode == .split {
            if suggestion.kind == .openTab, let tab = suggestion.tab, controller.model.selectedTab != nil {
                controller.splits.showBeside(tab)
            } else if let action = suggestion.action {
                action()
            } else if let url = suggestion.url {
                controller.splits.openBeside(url)
            }
            return
        }
        if suggestion.kind == .openTab, let tab = suggestion.tab {
            controller.activate(tab)
        } else if let action = suggestion.action {
            action()
        } else if let url = suggestion.url {
            controller.open(url, newTab: openNew)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        panel.needsDisplay = true
    }

    #if DEBUG
    /// Self-tests: type `text` (as if typed), then pick the selected row.
    func testType(_ text: String) {
        // Match a real edit. Inline completion requires a caret at the end.
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = text
            editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        } else {
            field.stringValue = text
        }
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    func testCommit() { commit(newTab: false) }
    var testSelectedIndex: Int { selectedIndex }
    var testInlineTarget: URL? { inline?.target }
    func testHoverRow(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        rows[index].mouseEntered(with: NSEvent())
    }
    #endif
}

/// The command bar's text field: plain, no focus ring.
final class CommandField: NSTextField {
    override var acceptsFirstResponder: Bool { true }
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentType = .addressField
    }

    required init?(coder: NSCoder) { fatalError() }
}

extension NSTextContentType {
    /// Address and command fields. Any declared type keeps AppKit's AutoFill
    /// heuristic from preparing its one-time-code popup (SafariPlatformSupport
    /// builds an NSWindow on the main thread each time a plain field takes focus:
    /// 3–5 ms after every ⌘L / ⌘T / ⌘K). URL fields get no AutoFill anyway.
    static let addressField = NSTextContentType(rawValue: "url")   // .URL (macOS 14), by value
}

/// Floating panel surface (command bar, ⌃Tab switcher): the style's panel
/// background, optionally tinted, hairline border, large soft shadow.
final class FloatingPanel: FlippedLayerView {
    var style: SharedStyle {
        didSet {
            if appearance?.name != style.panelAppearance?.name { appearance = style.panelAppearance }
            needsDisplay = true
        }
    }
    var onAppearance: (() -> Void)?

    init(style: SharedStyle) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        if let panelAppearance = style.panelAppearance { appearance = panelAppearance }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    private var radius: CGFloat { style.commandBarLook?.panelRadius ?? 13 }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.backgroundColor = style.panelBackground.cgColor
        layer.borderWidth = style.commandBarLook?.borderWidth ?? 0.5
        layer.borderColor = style.panelBorder.cgColor
        layer.shadowColor = style.panelShadow.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 30
        layer.shadowOffset = CGSize(width: 0, height: 12)
        onAppearance?()
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func mouseDown(with event: NSEvent) {}
}

/// One suggestion row: icon, title, secondary text, and a hint pill ("Switch to Tab").
final class CommandRow: HoverView {
    private let style: SharedStyle
    private let icon = SymbolLayer()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let hintPill = CALayer()
    /// Arc: the arrow plate after "Switch to Tab".
    private let hintArrow = SymbolLayer()
    /// The selection fill (inset vertically in Arc's look).
    private let selection = CALayer()
    var onClick: (() -> Void)?
    var isSelectedRow = false { didSet { if oldValue != isSelectedRow { needsDisplay = true } } }

    init(style: SharedStyle) {
        self.style = style
        super.init(frame: .zero)
        hintPill.actions = ["bounds": NSNull(), "position": NSNull()]
        selection.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(selection)
        layer?.addSublayer(hintPill)
        layer?.addSublayer(icon)
        if style.commandBarLook?.hintArrow == true {
            hintArrow.setSymbol("arrow.right", size: 11, weight: .semibold, scale: 2)
            layer?.addSublayer(hintArrow)
        }
        title.font = style.commandBarLook?.titleFont ?? .systemFont(ofSize: 14, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = style.commandBarLook?.subtitleFont ?? .systemFont(ofSize: 14)
        subtitle.lineBreakMode = .byTruncatingTail
        hint.font = .systemFont(ofSize: 11.5, weight: .semibold)
        for view in [title, subtitle, hint] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// What the row shows, to leave it alone when the next stage of results has the same for it.
    private struct Shown {
        var suggestion: Suggestion
        let image: NSImage?
        let scale: CGFloat
    }
    private var shown: Shown?

    /// The bar closed: no hover, and no action (or the tab it is about) kept alive.
    func park() {
        setHovered(false)
        setPressed(false)
        shown?.suggestion.action = nil
    }

    func configure(_ suggestion: Suggestion, scale: CGFloat) {
        let image: NSImage? = switch suggestion.kind {
        case .search, .command: nil
        case .url, .history: FaviconStore.shared.cachedIcon(for: suggestion.url)
        case .openTab: suggestion.tab?.favicon ?? FaviconStore.shared.cachedIcon(for: suggestion.url)
        }
        if let shown, shown.suggestion.showsSameText(as: suggestion), shown.suggestion.isBookmark == suggestion.isBookmark,
           shown.image === image, shown.scale == scale { return }
        shown = Shown(suggestion: suggestion, image: image, scale: scale)
        title.stringValue = suggestion.title
        switch suggestion.kind {
        case .search:
            icon.setSymbol("magnifyingglass", size: 13, weight: .medium, scale: scale)
            subtitle.stringValue = suggestion.subtitle
            hint.stringValue = ""
        case .url:
            if let image { icon.setImage(image) } else { icon.setSymbol("globe", size: 13, scale: scale) }
            subtitle.stringValue = ""
            hint.stringValue = ""
        case .history:
            if let image { icon.setImage(image) } else { icon.setSymbol(suggestion.isBookmark ? "star" : "clock", size: 13, scale: scale) }
            subtitle.stringValue = suggestion.subtitle
            hint.stringValue = ""
        case .openTab:
            if let image { icon.setImage(image) } else { icon.setSymbol("globe", size: 13, scale: scale) }
            subtitle.stringValue = suggestion.url.map { SuggestionEngine.display($0) } ?? ""
            hint.stringValue = suggestion.subtitle == "Split" ? "Split" : "Switch to Tab"
        case .command:
            icon.setSymbol("command", size: 13, scale: scale)
            subtitle.stringValue = ""
            hint.stringValue = suggestion.subtitle
        }
        hint.isHidden = hint.stringValue.isEmpty
        hintPill.isHidden = hint.isHidden
        hintArrow.isHidden = hint.isHidden
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(suggestion.title)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let look = style.commandBarLook
        // Row-relative: the panel's icon centre / text start minus the row inset.
        let inset = look?.rowInsetX ?? 0
        // Arc's single-icon suggestion container is 24 pt square.
        let iconSize: CGFloat = look == nil ? 16 : 24
        let iconX = look.map { $0.iconCenterX - inset - iconSize / 2 } ?? 12
        CATransaction.withoutAnimation {
            icon.frame = CGRect(x: iconX, y: (h - iconSize) / 2, width: iconSize, height: iconSize)
            selection.frame = bounds.insetBy(dx: 0, dy: look?.rowInsetY ?? 0)
        }
        var trailing = bounds.width - 12
        if look?.hintArrow == true, !hint.isHidden {
            // "Switch to Tab" then a 24 pt arrow plate, 10 pt from the end.
            let plate = NSRect(x: bounds.width - 34, y: (h - 24) / 2, width: 24, height: 24)
            let size = hint.fittingSize
            hint.frame = NSRect(x: plate.minX - 8 - size.width, y: (h - size.height) / 2, width: size.width, height: size.height)
            CATransaction.withoutAnimation {
                hintPill.frame = plate
                hintArrow.frame = plate
            }
            trailing = hint.frame.minX - 8
        } else if !hint.isHidden {
            let size = hint.fittingSize
            let pill = NSRect(x: trailing - size.width - 16, y: (h - 22) / 2, width: size.width + 16, height: 22)
            hint.frame = NSRect(x: pill.minX + 8, y: pill.minY + (22 - size.height) / 2, width: size.width, height: size.height)
            CATransaction.withoutAnimation { hintPill.frame = pill }
            trailing = pill.minX - 8
        }
        let x: CGFloat = look.map { $0.textX - inset - 2 } ?? 40
        // Keep enough of the destination visible to distinguish similar page titles.
        let available = max(0, trailing - x)
        let reserve = subtitle.stringValue.isEmpty || available < 184 ? 0 : min(160, floor(available * 0.38))
        let titleWidth = min(ceil(title.attributedStringValue.size().width) + 4, available - reserve)
        title.frame = NSRect(x: x, y: (h - 18) / 2, width: max(0, titleWidth), height: 18)
        let subX = title.frame.maxX + 8
        subtitle.frame = NSRect(x: subX, y: (h - 18) / 2, width: max(0, trailing - subX), height: 18)
        subtitle.isHidden = subtitle.frame.width < 20
    }

    override func updateLayer() {
        let look = style.commandBarLook
        let solid = isSelectedRow ? look?.selectionFill : nil
        selection.cornerRadius = look?.rowRadius ?? 8
        selection.cornerCurve = .continuous
        let hoverFill = isHovered ? style.rowSelected.withAlphaComponent(0.6) : nil
        selection.backgroundColor = isSelectedRow ? (solid ?? style.rowSelected).cgColor : hoverFill?.cgColor
        let light = solid != nil ? look?.selectionText : nil
        title.textColor = light ?? style.textPrimary
        subtitle.textColor = light?.withAlphaComponent(0.84) ?? style.textSecondary
        if look?.hintArrow == true {
            hint.textColor = light ?? style.textSecondary
            hintPill.backgroundColor = (light ?? style.textPrimary).withAlphaComponent(isSelectedRow ? 0.2 : 0.08).cgColor
            hintArrow.tint = (light ?? style.textSecondary).cgColor
            hintPill.cornerRadius = 4
            hintPill.shadowOpacity = 0
            icon.tint = (light ?? style.textSecondary).cgColor
            return
        }
        hint.textColor = style.hintPillText
        hintPill.backgroundColor = style.hintPill.cgColor
        hintPill.cornerRadius = 6
        hintPill.shadowOpacity = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0 : 0.08
        hintPill.shadowRadius = 1
        hintPill.shadowOffset = CGSize(width: 0, height: 0.5)
        icon.tint = style.textSecondary.cgColor
    }

    override func mouseDown(with event: NSEvent) { setPressed(true) }
    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
