import AppKit
import WebKit

/// A browser interface (one per preset: Brave = Horizontal, Arc = Vertical). The window controller owns the model and
/// the web content; a chrome only lays out its own controls around
/// `controller.webContainer` and reacts to model events. Switching interface
/// swaps the chrome without touching any tab or web view.
@MainActor
protocol BrowserChrome: AnyObject {
    init(controller: BrowserWindowController)
    /// Root view; the controller makes it fill the window's content view.
    var view: NSView { get }
    /// `view` is in the window: add `controller.webContainer` to your layout and
    /// position the traffic lights (`controller.browserWindow.trafficLights…`).
    func didInstall()
    /// About to be replaced: remove observers, timers, and give back the web container.
    func willUninstall()
    func handle(_ event: ModelEvent)
    /// ⌘L
    func focusAddressBar()
    /// ⌘T. Brave opens a new tab with its New Tab Page; Arc opens the command bar.
    func newTabRequested()
    /// ⌘S in Arc (hide sidebar). Brave has no sidebar.
    func toggleSidebar()
    /// Native view shown for a tab that has no page yet (Brave's New Tab Page). nil → empty.
    func newTabPage(for tab: Tab) -> NSView?
    /// A view to show instead of the tab's web view (Arc's split view: several
    /// web views side by side). nil → the tab's own web view.
    func pageView(for tab: Tab) -> NSView?
    /// The tab page commands (reload, zoom, view source…) act on when it is not
    /// the selected one: a page the chrome shows outside the model (Arc's Peek).
    /// nil → the selected tab.
    func focusedTab() -> Tab?
    /// ⌘W / Close Tab. Returns true if the chrome closed something itself (Arc:
    /// the Peek, or a split pane keeping its partner); false → the controller
    /// closes the selected tab.
    func closeTabRequested() -> Bool
    /// The selected tab changed to one whose page isn't loaded yet: show the new
    /// selection in the tab list now (it goes on screen before the ~30 ms web view
    /// is made); `handle(.selection)` follows as usual. Default: nothing.
    func showSelectionEarly()

    // Shared features (UI/Shared: split view, Peek, command bar, ⌃Tab switcher,
    // spaces). The controller runs them for every chrome; these hooks only let
    // a chrome restyle them and keep its own views in sync. All optional.

    /// Look of the shared overlays in this chrome. Default: `.neutral` (system colors).
    var sharedStyle: SharedStyle { get }
    /// A shared feature changed state (a split opened/closed, the Peek or the
    /// command bar opened/closed): redraw rows that show it. Default: nothing.
    func sharedFeaturesDidChange(_ change: SharedFeatureChange)
    /// A view the command bar hangs from for `mode` (Arc: its address pill on ⌘L).
    /// nil (default) → centered over the page area.
    func commandBarAnchor(for mode: CommandBarMode) -> NSView?
    /// Tabs the user multi-selected in the tab list, consumed by Add Split View
    /// (Arc's ⌘-click). Default: none.
    func takeTabsForSplit() -> [Tab]
    /// A shared overlay (command bar, ⌃Tab switcher) is about to select `tab`. Default: nothing.
    func willActivateTab(_ tab: Tab)
    /// New Space… / Edit Space… from the menu or command bar: show the chrome's
    /// own editor and return true (Arc's name and icon popover); false (default) → a
    /// shared name prompt.
    func presentSpaceEditor(for space: Space?) -> Bool
    /// Where a tab torn off another window would land if dropped at `point`
    /// (screen coordinates): an index into the current space's tabs, or nil
    /// when the point is not over this chrome's tab strip (BraveTearOff).
    func dropIndex(atScreenPoint point: NSPoint) -> Int?
    /// The view permission prompts and similar bubbles hang from (the address
    /// bar's site-info area). nil → the top-left of the page.
    var addressBarAnchor: NSView? { get }
}

extension BrowserChrome {
    func pageView(for tab: Tab) -> NSView? { nil }
    func focusedTab() -> Tab? { nil }
    func closeTabRequested() -> Bool { false }
    func showSelectionEarly() {}
    var sharedStyle: SharedStyle { .neutral }
    func sharedFeaturesDidChange(_ change: SharedFeatureChange) {}
    func commandBarAnchor(for mode: CommandBarMode) -> NSView? { nil }
    func takeTabsForSplit() -> [Tab] { [] }
    func willActivateTab(_ tab: Tab) {}
    func presentSpaceEditor(for space: Space?) -> Bool { false }
    func dropIndex(atScreenPoint point: NSPoint) -> Int? { nil }
    var addressBarAnchor: NSView? { nil }
}

/// Hosts the selected tab's web view (or a native New Tab Page), the find bar and
/// the link status bubble. Exactly one page view is in the hierarchy at a time,
/// so hidden tabs are invisible to WebKit and get suspended.
@MainActor
final class WebContainerView: NSView {
    private(set) var pageView: NSView?
    /// Created on first use: its search field and stack view cost several ms of
    /// launch time and an Auto Layout pass on every layout, for a bar most
    /// windows never show.
    private(set) lazy var findBar: FindBar = {
        let bar = FindBar()
        bar.isHidden = true
        addSubview(bar)
        hasFindBar = true
        return bar
    }()
    private var hasFindBar = false
    /// True while the find bar is on screen and not on its way out (never creates it).
    var isFindBarVisible: Bool { hasFindBar && !findBar.isHidden && !findBar.isClosing }
    private let status = StatusBubble()
    /// Optional bar across the top of the page area (e.g. the agent infobar);
    /// the page is laid out below it.
    var infobar: NSView? {
        didSet {
            guard infobar !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let infobar { addSubview(infobar) }
            needsLayout = true
        }
    }

    /// Optional view over the whole page area, above everything else (the Peek).
    var overlay: NSView? {
        didSet {
            guard overlay !== oldValue else { return }
            if oldValue?.superview === self { oldValue?.removeFromSuperview() }
            if let overlay {
                overlay.frame = bounds
                overlay.autoresizingMask = [.width, .height]
                addSubview(overlay)
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(status)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Optional panel docked at the left of the page (Brave sidebar, Features/BraveSidebar).
    /// It fades in and out; the page takes its new width at once (moving the page
    /// along would uncover the background beside it).
    var sidePanel: NSView? {
        didSet {
            guard sidePanel !== oldValue else { return }
            let fades = window?.isVisible == true && (sidePanel == nil) != (oldValue == nil)
            if let old = oldValue {
                if fades, sidePanel == nil {
                    Motion.disappear(old, duration: Motion.Duration.short) { [weak self, weak old] in
                        guard let old, old !== self?.sidePanel else { return }
                        old.removeFromSuperview()
                        Motion.reset(old)
                    }
                } else {
                    old.removeFromSuperview()
                }
            }
            if let sidePanel {
                Motion.reset(sidePanel)
                addSubview(sidePanel, positioned: .below, relativeTo: status)
                if fades { Motion.appear(sidePanel, duration: Motion.Duration.short) }
            }
            needsLayout = true
        }
    }

    /// The next `show(_:)` leaves the outgoing page under the new one for this
    /// long, so a transition (Open Peek as Tab) has something to play over.
    var holdsOutgoingPage: TimeInterval = 0
    private weak var outgoingPage: NSView?

    /// A same-tab handoff (for example the new-tab page), or a neutral
    /// background while a different tab paints for the first time.
    private weak var cover: NSView?
    private weak var preview: TabFrameView?
    #if DEBUG
    var switchFrame: NSImage? { preview?.picture.image }
    #endif
    var isCovered: Bool { cover != nil }

    func show(_ view: NSView?, keepingOutgoing: Bool = false) {
        guard view !== pageView else { return }
        uncover()
        let hold = holdsOutgoingPage
        holdsOutgoingPage = 0
        dropOutgoingPage()
        // Only if it is still ours: the chrome may have moved that web view into
        // the new page view meanwhile (Arc's split panes re-parent both tabs').
        if let old = pageView, old.superview === self {
            if keepingOutgoing, view != nil {
                cover = old
            } else if hold > 0 {
                outgoingPage = old
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.scaled(hold)) { [weak self, weak old] in
                    if let self, self.outgoingPage === old { self.dropOutgoingPage() }
                }
            } else {
                old.removeFromSuperview()
            }
        }
        pageView = view
        if let view {
            // Its final place at once: the full bounds first, with the side panel or an infobar open, made the page
            // lay itself out twice per switch.
            view.frame = cover?.frame ?? pageFrame
            view.autoresizingMask = [.width, .height]
            addSubview(view, positioned: .below, relativeTo: cover ?? status)
            if infobar != nil || sidePanel != nil { needsLayout = true }
        }
    }

    /// Never leave another tab under the selected address. A live tab can
    /// display its own last frame while WebKit reattaches the remote layers.
    func showPage(_ webView: WKWebView, of tab: Tab, sameTab: Bool) {
        let visible = pageView != nil && window?.isVisible == true && !Bench.off("Cover")
        let waits = visible && !tab.hasBeenPresented
        let frame = tab.takeFrame()
        show(webView, keepingOutgoing: waits && sameTab)
        if waits {
            if !sameTab {
                let blank = CoverShield(frame: webView.frame)
                blank.wantsLayer = true
                blank.autoresizingMask = [.width, .height]
                addSubview(blank, positioned: .above, relativeTo: webView)
                cover = blank
            }
            tab.whenPresented(timeout: Self.newPageCoverTimeout) { [weak self, weak webView, weak cover] in
                guard let self, self.pageView === webView, self.cover === cover else { return }
                self.uncover()
            }
            return
        }
        tab.didShowWithoutWaiting()
        guard visible, !sameTab, let frame, frame.size == webView.bounds.size else { return }
        let still = TabFrameView(frame: webView.frame, picture: frame.picture)
        still.autoresizingMask = [.width, .height]
        addSubview(still, positioned: .above, relativeTo: webView)
        preview = still
        let remove: @MainActor @Sendable () -> Void = { [weak still] in still?.removeFromSuperview() }
        WebKitPrivate.doAfterNextPresentationUpdate(webView, remove)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: remove)
    }

    static let newPageCoverTimeout: TimeInterval = 4

    func uncover() {
        preview?.removeFromSuperview()
        preview = nil
        if let old = cover, old !== pageView, old.superview === self { old.removeFromSuperview() }
        cover = nil
    }

    private func dropOutgoingPage() {
        if let old = outgoingPage, old.superview === self, old !== pageView { old.removeFromSuperview() }
        outgoingPage = nil
    }

    func setHoveredLink(_ url: URL?) { status.show(url) ; needsLayout = true }

    /// Find bar in (creating it on first use): fades in, dropping a few points.
    func showFindBar() {
        let bar = findBar
        let wasVisible = isFindBarVisible
        bar.isClosing = false
        bar.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard !wasVisible, let layer = bar.layer else { return }
        Motion.appear(bar, from: Motion.scale(0.98, of: layer, dy: Motion.down(-6, for: bar)), duration: Motion.Duration.medium)
    }

    /// Find bar out: `isFindBarVisible` is false at once, the bar fades.
    func hideFindBar() {
        guard isFindBarVisible else { return }
        let bar = findBar
        bar.endFind()
        bar.isClosing = true
        Motion.disappear(bar, duration: Motion.Duration.short) {
            guard bar.isClosing else { return }   // shown again meanwhile
            bar.isClosing = false
            bar.isHidden = true
        }
    }

    /// What the infobar (above) and the side panel (beside it) leave for the page.
    private var pageFrame: NSRect {
        let top = infobar.map { $0.fittingSize.height } ?? 0
        let inset = min(sidePanel?.frame.width ?? 0, bounds.width)
        return NSRect(x: inset, y: top, width: bounds.width - inset, height: bounds.height - top)
    }

    override func layout() {
        super.layout()
        let pageFrame = pageFrame, top = pageFrame.minY, inset = pageFrame.minX
        infobar?.frame = NSRect(x: inset, y: 0, width: bounds.width - inset, height: top)
        sidePanel?.frame = NSRect(x: 0, y: 0, width: inset, height: bounds.height)
        // Fullscreen may be laying out the same page in another window.
        if let pageView, pageView.superview === self { pageView.frame = pageFrame }
        cover?.frame = pageFrame
        preview?.frame = pageFrame
        // Hidden bars are not measured (fittingSize runs Auto Layout).
        overlay?.frame = bounds
        if isFindBarVisible {
            findBar.style(for: Preferences.shared.interface)
            let size = findBar.fittingSize
            findBar.frame = NSRect(x: bounds.maxX - size.width - 12, y: top + 8, width: size.width, height: size.height)
        }
        if !status.isHidden {
            let statusSize = status.fittingSize
            status.frame = NSRect(x: inset, y: bounds.maxY - statusSize.height,
                                  width: min(statusSize.width, bounds.width * 0.6), height: statusSize.height)
        }
    }
}

/// The incoming web view takes input from the first frame.
private final class TabFrameView: NSView {
    let picture: SurfaceImage

    init(frame: NSRect, picture: SurfaceImage) {
        self.picture = picture
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never   // the layer keeps the contents it is given
        layer?.contentsGravity = .resize
        layer?.contents = picture.contents
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class CoverShield: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
    }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Bottom-left URL bubble shown while hovering a link (Brave and Arc both have one).
/// Fades in and out like Chromium's (120 ms in, 200 ms out).
final class StatusBubble: NSView {
    private let label = NSTextField(labelWithString: "")
    /// Fading out: hidden once the fade ends unless a link is hovered again.
    private var isLeaving = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.maskedCorners = [.layerMaxXMaxYCorner]
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.textColor = .secondaryLabelColor
        addSubview(label)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var fittingSize: NSSize {
        let size = label.fittingSize
        return NSSize(width: size.width + 14, height: 22)
    }

    override func layout() {
        label.frame = NSRect(x: 7, y: 3, width: bounds.width - 14, height: 16)
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 0.5
    }

    override var wantsUpdateLayer: Bool { true }

    func show(_ url: URL?) {
        guard let url else {
            guard !isHidden, !isLeaving else { return }
            isLeaving = true
            Motion.disappear(self, duration: 0.2) { [weak self] in
                guard let self, self.isLeaving else { return }
                self.isLeaving = false
                self.isHidden = true
            }
            return
        }
        // Without credentials: "https://bank.com@evil.example/" must not read as bank.com.
        label.stringValue = URLDisplay.editString(url)
        guard isHidden || isLeaving else { return }
        isLeaving = false
        isHidden = false
        Motion.appear(self, duration: 0.12)
    }
}

/// Find-in-page bar (⌘F), driven by WKWebView.find.
@MainActor
final class FindBar: NSView, NSSearchFieldDelegate {
    let field = NSSearchField()
    private let previous = NSButton(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Previous")!, target: nil, action: nil)
    private let next = NSButton(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Next")!, target: nil, action: nil)
    private let done = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Done")!, target: nil, action: nil)
    private let result = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private var braveStyle = false
    /// Runs a search: (text, backwards) → found.
    var onFind: ((String, Bool) -> Void)?
    var onClose: (() -> Void)?
    /// Fading out (WebContainerView.hideFindBar).
    var isClosing = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        shadow = NSShadow()
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        field.placeholderString = "Find in page"
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self
        field.action = #selector(search)
        result.textColor = .secondaryLabelColor
        result.font = .systemFont(ofSize: 11)
        for (button, action) in [(previous, #selector(findPrevious)), (next, #selector(findNext)), (done, #selector(close))] {
            button.isBordered = false
            button.target = self
            button.action = action
        }
        for control in [field, result, previous, next, done] as [NSView] { stack.addArrangedSubview(control) }
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }

    func style(for preset: Interface) {
        let brave = preset == .brave
        guard braveStyle != brave else { return }
        braveStyle = brave
        layer?.cornerRadius = brave ? 8 : 10
        let horizontal: CGFloat = brave ? 16 : 8
        let vertical: CGFloat = brave ? 8 : 6
        stack.edgeInsets = NSEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    private weak var searchView: WKWebView?
    private var query = ""
    var matchDescription: String { result.stringValue }

    private static let findSelector = NSSelectorFromString("_findString:options:maxCount:")
    private static let delegateGetter = NSSelectorFromString("_findDelegate")
    private static let delegateSetter = NSSelectorFromString("_setFindDelegate:")

    private func showResult(_ text: String) {
        guard result.stringValue != text else { return }
        result.stringValue = text
        superview?.needsLayout = true
    }

    func endFind() {
        if let chromium = searchView as? ChromiumWebView {
            chromium.stopFinding()
            chromium.onFindResult = nil
            searchView = nil
            query = ""
            showResult("")
            return
        }
        if let view = searchView, view.responds(to: Self.delegateGetter),
           view.perform(Self.delegateGetter)?.takeUnretainedValue() === self {
            let hide = NSSelectorFromString("_hideFindUI")
            if view.responds(to: hide) { _ = view.perform(hide) }
            _ = view.perform(Self.delegateSetter, with: nil)
        } else if let view = searchView {
            view.evaluateJavaScript("window.getSelection().removeAllRanges()")
        }
        searchView = nil
        query = ""
        showResult("")
    }

    func find(_ text: String, backwards: Bool, in webView: WKWebView?) {
        guard let webView, !text.isEmpty else { endFind(); return }
        if searchView !== webView { endFind(); searchView = webView }
        if query != text { showResult("") }
        query = text
        if let chromium = webView as? ChromiumWebView {
            // Chromium's own find (its highlight; the next call with the same text goes to the next match). Its
            // WebKit page is empty: WebKit's find there found nothing.
            chromium.onFindResult = { [weak self, weak chromium] count, active, final in
                guard let self, let chromium, self.searchView === chromium, self.query == text else { return }
                if count > 0 { self.showResult(active > 0 ? "\(active)/\(count)" : "\(count) matches") }
                else if final { self.showResult("No results") }
            }
            chromium.find(text, forward: !backwards)
            return
        }
        if webView.responds(to: Self.findSelector), webView.responds(to: Self.delegateGetter),
           webView.responds(to: Self.delegateSetter), let method = webView.method(for: Self.findSelector) {
            let current = webView.perform(Self.delegateGetter)?.takeUnretainedValue()
            if current == nil || current === self {
                if current == nil { _ = webView.perform(Self.delegateSetter, with: self) }
                typealias Find = @convention(c) (WKWebView, Selector, NSString, UInt, UInt) -> Void
                // _WKFindOptions: case-insensitive, wrap, native indicator and match index.
                let options: UInt = 1 | (1 << 4) | (1 << 6) | (1 << 9) | (backwards ? 1 << 3 : 0)
                unsafeBitCast(method, to: Find.self)(webView, Self.findSelector, text as NSString, options, UInt(UInt32.max - 1))
                return
            }
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(text, configuration: configuration) { [weak self, weak webView] response in
            guard let self, searchView === webView, query == text else { return }
            showResult(response.matchFound ? "" : "No results")
        }
    }

    @objc(_webView:didFindMatches:forString:withMatchIndex:)
    func found(_ view: WKWebView, count: UInt, text: String, index: Int) {
        guard view === searchView, query == text else { return }
        showResult(index >= 0 && UInt(index) < count ? "\(index + 1)/\(count)" : "\(count) matches")
    }

    @objc(_webView:didFailToFindString:)
    func noMatches(_ view: WKWebView, text: String) {
        guard view === searchView, query == text else { return }
        showResult("No results")
    }

    @objc private func search() { onFind?(field.stringValue, false) }
    @objc func findNext() { onFind?(field.stringValue, false) }
    @objc func findPrevious() { onFind?(field.stringValue, true) }
    @objc private func close() { onClose?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { onClose?(); return true }
        if selector == #selector(insertNewline(_:)) {
            onFind?(field.stringValue, NSEvent.modifierFlags.contains(.shift)); return true
        }
        return false
    }
}
