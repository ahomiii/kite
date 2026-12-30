import UIKit
import WebKit

/// iPhone (compact width) chrome, Safari 26's compact layout in Kite's look: a floating
/// glass bar at the bottom (back, the address pill with page menu, site and reload, tabs)
/// that shrinks to the site's name while scrolling down and comes back on scroll up,
/// a tap or at the end of the page. Swiping the bar sideways switches tabs (past the last
/// one opens a new tab), swiping it up opens the tab overview. Tapping the pill lifts it
/// above the keyboard with the suggestions list behind it.
///
/// `Preferences.addressBarAtBottom == false` is Safari's top layout: the pill at the top
/// and a toolbar (back, forward, share, bookmarks, tabs) at the bottom. It switches live.
///
/// Cheap by design: scroll tracking is a KVO callback with a subtraction and a compare (no
/// per-frame layout; the bar animates only when its state flips), no timers.
@MainActor
final class PhoneChrome: UIViewController, BrowserChrome, UIGestureRecognizerDelegate {
    unowned let browser: BrowserViewController
    private let store: TabStore

    let pill = PhoneAddressPill()
    /// Merge distance under the bar's 8 pt gaps: separate glass at rest (Safari), melting
    /// into the pill as the buttons shrink into its ends on collapse.
    private let bottomContainer = PassthroughEffectView.glassContainer(spacing: 6)
    private let topContainer = PassthroughEffectView.glassContainer(spacing: 6)
    private let backButton = KiteGlassButton(symbol: "chevron.backward", label: "Back")
    private let tabsButton = KiteGlassButton(symbol: "square.on.square", label: "Tabs")
    private let cancelButton = KiteGlassButton(symbol: "xmark", label: "Cancel", size: 16, weight: .semibold)
    /// Top layout: the toolbar at the bottom.
    private let toolbar = KiteGlassView(interactive: false)
    private let toolbarBack = UIButton(type: .system)
    private let toolbarForward = UIButton(type: .system)
    private let toolbarShare = UIButton(type: .system)
    private let toolbarBookmarks = UIButton(type: .system)
    private let toolbarTabs = UIButton(type: .system)
    /// Behind the status bar over web pages: the page's theme colour (Safari).
    private let statusBackdrop = UIView()
    private var suggestions: SuggestionsController?

    private(set) var atBottom = Preferences.shared.addressBarAtBottom
    private(set) var collapsed = false
    private(set) var addressEditing = false
    private var keyboardHeight: CGFloat = 0
    /// The keyboard on screen is the page's (`pageHasFocus`): the bottom bar goes under it.
    private var pageKeyboard = false
    private(set) lazy var swipe = PhoneTabSwipe(chrome: self)

    private weak var observedWebView: KiteWebView?
    private var scrollObservation: NSKeyValueObservation?
    private var themeObservations: [NSKeyValueObservation] = []
    private var lastOffset: CGFloat = 0
    private var scrollTravel: CGFloat = 0
    private var notificationTokens: [NSObjectProtocol] = []
    private var edgeInteractions: [UIInteraction] = []

    init(browser: BrowserViewController) {
        self.browser = browser
        self.store = browser.store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        let tokens = notificationTokens
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }

    override func loadView() { view = PassthroughView() }

    // MARK: Setup

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "phoneChrome"
        statusBackdrop.isUserInteractionEnabled = false
        statusBackdrop.isHidden = true
        view.addSubview(statusBackdrop)
        view.addSubview(topContainer)
        view.addSubview(bottomContainer)

        bottomContainer.contentView.addSubview(backButton)
        bottomContainer.contentView.addSubview(tabsButton)
        bottomContainer.contentView.addSubview(toolbar)
        placePillContainer()
        ReloadOptions.attach(to: pill.reloadButton, in: browser)   // long press: without blockers, from origin

        backButton.button.accessibilityIdentifier = "back"
        backButton.button.addAction(UIAction { [weak self] _ in self?.goBack() }, for: .primaryActionTriggered)
        backButton.button.menu = backMenu()
        tabsButton.button.accessibilityIdentifier = "tabs"
        tabsButton.button.addAction(UIAction { [weak self] _ in self?.showTabOverview() }, for: .primaryActionTriggered)
        tabsButton.button.menu = tabsMenu()
        cancelButton.button.accessibilityIdentifier = "cancelEditing"
        cancelButton.button.addAction(UIAction { [weak self] _ in self?.pill.endEditing() }, for: .primaryActionTriggered)
        cancelButton.setShown(false)

        let toolbarItems: [(UIButton, String, String, String)] = [
            (toolbarBack, "chevron.backward", "Back", "toolbarBack"), (toolbarForward, "chevron.forward", "Forward", "toolbarForward"),
            (toolbarShare, "square.and.arrow.up", "Share", "toolbarShare"), (toolbarBookmarks, "book", "Bookmarks", "toolbarBookmarks"),
            (toolbarTabs, "square.on.square", "Tabs", "toolbarTabs"),
        ]
        for (button, symbol, label, identifier) in toolbarItems {
            button.setImage(Design.symbol(symbol, size: 19, weight: .medium), for: .normal)
            button.accessibilityLabel = label
            button.accessibilityIdentifier = identifier
            button.tintColor = Design.textPrimary
            toolbar.contentView.addSubview(button)
        }
        toolbarBack.addAction(UIAction { [weak self] _ in self?.goBack() }, for: .primaryActionTriggered)
        toolbarBack.menu = backMenu()
        toolbarForward.addAction(UIAction { [weak self] _ in self?.store.selected?.goForward() }, for: .primaryActionTriggered)
        toolbarShare.addAction(UIAction { [weak self] _ in self?.share(from: self?.toolbarShare) }, for: .primaryActionTriggered)
        toolbarBookmarks.addAction(UIAction { [weak self] _ in self.map { Panels.showLibrary($0.browser) } }, for: .primaryActionTriggered)
        toolbarTabs.addAction(UIAction { [weak self] _ in self?.showTabOverview() }, for: .primaryActionTriggered)
        toolbarTabs.menu = tabsMenu()

        configurePill()

        for container in [bottomContainer, topContainer] {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(barPanned(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            container.addGestureRecognizer(pan)
        }

        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.keyboardWillChange(note) }
        })
        notificationTokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.keyboardWillChange(note, hiding: true) }
        })
        notificationTokens.append(center.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { [weak self] note in
            let key = note.userInfo?["key"] as? String
            MainActor.assumeIsolated { self?.preferencesChanged(key) }
        })
        applyPrivateLook()
    }

    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil {
            // Replaced by the iPad chrome (rotation, unfolding, a wider window): leave the page as found.
            swipe.cancel()
            detachWebView()
            browser.pageContainer.transform = .identity
            browser.additionalSafeAreaInsets = .zero
        }
    }

    private lazy var addressDrop = AddressBarDrop(isEditing: { [weak self] in self?.pill.isEditing ?? true }) { [weak self] text in
        self?.browser.navigate(text)
    }

    private func configurePill() {
        pill.addInteraction(UIDropInteraction(delegate: addressDrop))
        pill.onTap = { [weak self] in
            guard let self else { return }
            if self.collapsed { self.setCollapsed(false) } else { self.pill.beginEditing() }
        }
        pill.onBeginEditing = { [weak self] in
            guard let self else { return }
            WebEngine.shared.prepareSpareWebView(isPrivate: self.store.isPrivate)
            self.beginEditingUI()
        }
        pill.onEndEditing = { [weak self] in self?.endEditingUI() }
        pill.onTextChange = { [weak self] text in self?.suggestions?.update(text: text) }
        pill.onSubmit = { [weak self] text, completion in
            guard let self else { return }
            if let completion { self.browser.navigate(completion.absoluteString) } else { self.browser.navigate(text) }
        }
        pill.onReload = { [weak self] in self?.store.selected?.reload() }
        pill.onStop = { [weak self] in self?.store.selected?.stop() }
        pill.contextMenu = { [weak self] in self?.pillMenu() }
        pill.menuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.pageMenuElements() ?? [])
        }])
    }

    /// The pill (and Cancel next to it) live in the bottom container (bottom layout) or
    /// the top one.
    private func placePillContainer() {
        let container = atBottom ? bottomContainer : topContainer
        container.contentView.addSubview(pill)
        container.contentView.addSubview(cancelButton)
        toolbar.isHidden = atBottom
        backButton.isHidden = !atBottom
        tabsButton.isHidden = !atBottom
        attachEdgeEffects()
    }

    // MARK: Layout

    /// The window's own safe area, never including the insets this chrome adds for its bars
    /// (reading the browser view's safe area minus ours can mix a value from before and after
    /// an update, and the bar would grow from its own inset).
    private var systemInsets: UIEdgeInsets {
        if let window = view.window { return window.safeAreaInsets }
        let total = browser.view.safeAreaInsets, added = browser.additionalSafeAreaInsets
        return UIEdgeInsets(top: max(0, total.top - added.top), left: max(0, total.left - added.left),
                            bottom: max(0, total.bottom - added.bottom), right: max(0, total.right - added.right))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Now in a window (its safe area is the real one): lay out again.
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !swipe.isActive else { return }
        layoutBars()
    }

    private struct Frames {
        var back = CGRect.zero, pill = CGRect.zero, tabs = CGRect.zero, cancel = CGRect.zero, toolbar = CGRect.zero
    }

    static let barHeight = Design.phoneBarHeight
    private static let spacing = Design.phoneBarSpacing

    /// Safari's bar sits as far from the screen's sides as from its bottom (the home
    /// indicator's safe area), so it follows the display's corners; 10 pt without one.
    static func barEdge(_ safe: UIEdgeInsets) -> CGFloat { safe.bottom > 0 ? min(safe.bottom, 34) : 10 }

    /// The bar's horizontal extent: Safari's edge, the safe area, and a maximum width on
    /// wide windows (the Duo's inner display) so the bar never stretches edge to edge.
    static func barSpan(width: CGFloat, safe: UIEdgeInsets, editing: Bool) -> (CGFloat, CGFloat) {
        let edge = editing ? 8 : barEdge(safe)
        var x0 = max(safe.left + (editing ? 8 : 0), edge), x1 = width - max(safe.right + (editing ? 8 : 0), edge)
        let maxWidth = editing ? Design.phoneEditingMaxWidth : Design.phoneBarMaxWidth
        if x1 - x0 > maxWidth { let mid = (x0 + x1) / 2; x0 = mid - maxWidth / 2; x1 = mid + maxWidth / 2 }
        return (x0, x1)
    }

    /// A display with a sensor column down one side (the iPhone Duo's outer display, about
    /// 84 pt on the right): Safari puts its round buttons in that column and gives the pill
    /// the rest. The column's width (negative: on the left), or nil.
    static func sideRail(_ safe: UIEdgeInsets) -> CGFloat? {
        let minimum: CGFloat = 64
        if safe.right >= minimum, safe.right > safe.left { return safe.right }
        if safe.left >= minimum, safe.left > safe.right { return -safe.left }
        return nil
    }

    private func frames() -> Frames {
        let bounds = view.bounds, safe = systemInsets
        let height = Self.barHeight, spacing = Self.spacing
        var (x0, x1) = Self.barSpan(width: bounds.width, safe: safe, editing: addressEditing && atBottom)
        let barY = bounds.height - Self.barEdge(safe) - height
        var f = Frames()
        if atBottom, let rail = Self.sideRail(safe), !addressEditing {
            // Pill 24 pt inside the main area; tabs in the column beside it, back above tabs.
            let margin: CGFloat = 24
            let main = rail > 0 ? (0, bounds.width - rail) : (-rail, bounds.width)
            let column = rail > 0 ? bounds.width - margin - height : margin
            f.pill = CGRect(x: main.0 + margin, y: barY, width: main.1 - main.0 - 2 * margin, height: height)
            f.tabs = CGRect(x: column, y: barY, width: height, height: height)
            f.back = f.tabs.offsetBy(dx: 0, dy: -height - spacing)
            if collapsed {
                let small = Design.phoneCollapsedHeight
                let width = pill.collapsedWidth()
                let y = bounds.height - (safe.bottom > 0 ? max(safe.bottom - 20, 6) : 6) - small
                f.pill = CGRect(x: (main.0 + main.1 - width) / 2, y: y, width: width, height: small)
                f.back = CGRect(x: f.pill.minX, y: y, width: small, height: small)
                f.tabs = CGRect(x: f.pill.maxX - small, y: y, width: small, height: small)
            }
            f.cancel = f.tabs
        } else if atBottom {
            if addressEditing {
                let y = keyboardHeight > 0 ? bounds.height - keyboardHeight - height - 8 : barY
                f.pill = CGRect(x: x0, y: y, width: x1 - x0 - height - spacing, height: height)
                f.cancel = CGRect(x: x1 - height, y: y, width: height, height: height)
                (x0, x1) = Self.barSpan(width: bounds.width, safe: safe, editing: false)
                f.back = CGRect(x: x0, y: y, width: height, height: height)
                f.tabs = CGRect(x: x1 - height, y: y, width: height, height: height)
            } else if collapsed {
                let small = Design.phoneCollapsedHeight
                let width = pill.collapsedWidth()
                let y = bounds.height - (safe.bottom > 0 ? max(safe.bottom - 20, 6) : 6) - small
                f.pill = CGRect(x: (bounds.width - width) / 2, y: y, width: width, height: small)
                f.back = CGRect(x: f.pill.minX, y: y, width: small, height: small)
                f.tabs = CGRect(x: f.pill.maxX - small, y: y, width: small, height: small)
                f.cancel = f.tabs
            } else {
                f.back = CGRect(x: x0, y: barY, width: height, height: height)
                f.tabs = CGRect(x: x1 - height, y: barY, width: height, height: height)
                f.pill = CGRect(x: f.back.maxX + spacing, y: barY, width: f.tabs.minX - spacing - f.back.maxX - spacing, height: height)
                f.cancel = f.tabs
            }
        } else {
            let pillHeight = Design.phoneTopPillHeight
            let topY = safe.top + 4
            // The top pill runs closer to the sides than the bottom bar (no corners there).
            var (t0, t1) = (max(safe.left, 16), bounds.width - max(safe.right, 16))
            let maxWidth = Design.phoneEditingMaxWidth
            if t1 - t0 > maxWidth { let mid = (t0 + t1) / 2; t0 = mid - maxWidth / 2; t1 = mid + maxWidth / 2 }
            let (x0, x1) = (t0, t1)
            if addressEditing {
                f.pill = CGRect(x: x0, y: topY, width: x1 - x0 - pillHeight - spacing, height: pillHeight)
                f.cancel = CGRect(x: x1 - pillHeight, y: topY, width: pillHeight, height: pillHeight)
            } else if collapsed {
                let small: CGFloat = 28
                let width = pill.collapsedWidth()
                f.pill = CGRect(x: (bounds.width - width) / 2, y: max(safe.top - 8, 2), width: width, height: small)
                f.cancel = CGRect(x: f.pill.maxX - small, y: f.pill.minY, width: small, height: small)
            } else {
                f.pill = CGRect(x: x0, y: topY, width: x1 - x0, height: pillHeight)
                f.cancel = CGRect(x: x1 - pillHeight, y: topY, width: pillHeight, height: pillHeight)
            }
            let hidden = collapsed || (addressEditing && keyboardHeight > 0) || pageKeyboard
            let (b0, b1) = Self.barSpan(width: bounds.width, safe: safe, editing: false)
            f.toolbar = CGRect(x: b0, y: hidden ? bounds.height + 20 : barY, width: b1 - b0, height: height)
        }
        // A keyboard for the page (a form field, Find on Page) covers the bottom bar: the bar
        // goes down under it. (With a hardware keyboard WebKit's form bar comes without a
        // keyboard notification, so the bar stays.)
        if atBottom, !addressEditing, pageKeyboard {
            let drop = bounds.height + 20 - min(f.pill.minY, f.back.minY)
            for keyPath in [\Frames.pill, \Frames.back, \Frames.tabs, \Frames.cancel] { f[keyPath: keyPath].origin.y += drop }
        }
        return f
    }

    /// Puts the bars where the state (layout, collapsed, addressEditing, keyboard) wants them.
    /// Call inside an animation block to animate.
    private func layoutBars() {
        let bounds = view.bounds, safe = systemInsets
        let f = frames()
        // Containers: full-width strips (they let touches through where there is no glass).
        if atBottom {
            let top = min(f.pill.minY, f.back.minY) - 24
            bottomContainer.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
            topContainer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        } else {
            let bottom = max(f.pill.maxY, f.cancel.maxY) + 24
            topContainer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bottom)
            let top = min(f.toolbar.minY, bounds.height) - 24
            bottomContainer.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top + 40))
        }
        let pillContainer = atBottom ? bottomContainer : topContainer
        func local(_ rect: CGRect, in container: UIView) -> CGRect { rect.offsetBy(dx: -container.frame.minX, dy: -container.frame.minY) }
        pill.frame = local(f.pill, in: pillContainer)
        pill.layoutIfNeeded()
        cancelButton.frame = local(f.cancel, in: pillContainer)
        cancelButton.setShown(addressEditing)
        if atBottom {
            backButton.frame = local(f.back, in: bottomContainer)
            tabsButton.frame = local(f.tabs, in: bottomContainer)
            let showButtons = !addressEditing && !collapsed
            backButton.setShown(showButtons)
            tabsButton.setShown(showButtons)
        } else {
            toolbar.frame = local(f.toolbar, in: bottomContainer)
            toolbar.cornerRadiusOverride = nil
            let buttons = [toolbarBack, toolbarForward, toolbarShare, toolbarBookmarks, toolbarTabs]
            let width = f.toolbar.width / CGFloat(buttons.count)
            for (index, button) in buttons.enumerated() {
                button.frame = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: f.toolbar.height)
            }
            toolbar.setMaterialized(!collapsed && !(addressEditing && keyboardHeight > 0) && !pageKeyboard)
        }

        // Top layout: the page's colour runs behind the pill too (Safari's tinted top bar).
        let backdropBottom = atBottom || addressEditing ? safe.top : f.pill.maxY + (collapsed ? 4 : 6)
        statusBackdrop.frame = CGRect(x: 0, y: 0, width: bounds.width, height: backdropBottom)
        layoutSuggestions(f)
        updateSafeAreaInsets()
    }

    /// The page's safe area clears the expanded bars (pages scroll under the glass). It
    /// stays the same while the bar collapses, so scrolling never relayouts the page.
    private func updateSafeAreaInsets() {
        // Replaced (fading out): the page's insets are the new chrome's.
        guard parent === browser else { return }
        let bounds = view.bounds, safe = systemInsets
        let barTop = bounds.height - Self.barEdge(safe) - Self.barHeight
        var insets = UIEdgeInsets.zero
        insets.bottom = max(0, bounds.height - barTop - safe.bottom + 4)
        if !atBottom { insets.top = 4 + Design.phoneTopPillHeight + 6 }
        if browser.additionalSafeAreaInsets != insets {
            browser.additionalSafeAreaInsets = insets
            DispatchQueue.main.async { [weak self] in self?.keepPageBelowTopInset() }
        }
    }

    /// A page at (or above) its top stays just below the top inset when the insets change
    /// or the chrome takes over a web view (e.g. an iPad window going compact): otherwise it
    /// starts under the status bar.
    private func keepPageBelowTopInset() {
        guard let scrollView = observedWebView?.scrollView, !scrollView.isTracking, !scrollView.isDecelerating,
              scrollView.refreshControl?.isRefreshing != true else { return }
        let top = -scrollView.adjustedContentInset.top
        if scrollView.contentOffset.y <= 0, scrollView.contentOffset.y != top {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: top), animated: false)
            lastOffset = top
        }
    }

    private func layoutSuggestions(_ f: Frames) {
        guard let suggestions else { return }
        let safe = systemInsets
        suggestions.view.frame = view.bounds
        if atBottom {
            suggestions.contentInsets = UIEdgeInsets(top: safe.top + 4, left: 0, bottom: view.bounds.height - f.pill.minY + 8, right: 0)
        } else {
            suggestions.contentInsets = UIEdgeInsets(top: f.pill.maxY + 8, left: 0, bottom: max(keyboardHeight, safe.bottom) + 8, right: 0)
        }
    }

    // MARK: Collapse on scroll

    func setCollapsed(_ value: Bool, animated: Bool = true) {
        guard value != collapsed else { return }
        if value && (addressEditing || swipe.isActive) { return }
        collapsed = value
        pill.isCollapsed = value
        let changes = {
            self.layoutBars()
            self.pill.layoutIfNeeded()
        }
        if animated, view.window != nil {
            Design.spring(Design.barSpring, animations: changes)
        } else {
            changes()
        }
    }

    private func attach(_ webView: KiteWebView?) {
        guard webView !== observedWebView else { return }
        detachWebView()
        guard let webView else { attachEdgeEffects(); return }
        observedWebView = webView
        let scrollView = webView.scrollView
        lastOffset = scrollView.contentOffset.y
        scrollTravel = 0
        scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated { self?.scrolled(scrollView) }
        }
        themeObservations = [
            webView.observe(\.themeColor) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateStatusBackdrop() } },
            webView.observe(\.underPageBackgroundColor) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateStatusBackdrop() } },
        ]
        PullToRefresh.attach(to: webView)
        attachEdgeEffects()
        DispatchQueue.main.async { [weak self] in self?.keepPageBelowTopInset() }
    }

    private func detachWebView() {
        scrollObservation = nil
        themeObservations = []
        observedWebView = nil
    }

    /// iOS 26: the scroll edge effect (content softens under the glass bars).
    private func attachEdgeEffects() {
        guard #available(iOS 26.0, *) else { return }
        for interaction in edgeInteractions { interaction.view?.removeInteraction(interaction) }
        edgeInteractions = []
        guard let scrollView = observedWebView?.scrollView else { return }
        let bottom = UIScrollEdgeElementContainerInteraction()
        bottom.scrollView = scrollView
        bottom.edge = .bottom
        bottomContainer.addInteraction(bottom)
        edgeInteractions.append(bottom)
        if !atBottom {
            let top = UIScrollEdgeElementContainerInteraction()
            top.scrollView = scrollView
            top.edge = .top
            topContainer.addInteraction(top)
            edgeInteractions.append(top)
        }
    }

    /// Called for every scroll frame: frame math only.
    private func scrolled(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        let delta = y - lastOffset
        lastOffset = y
        guard !addressEditing, !swipe.isActive, scrollView.isTracking || scrollView.isDecelerating else { return }
        let top = -scrollView.adjustedContentInset.top
        let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        if y <= top + 2 { setCollapsed(false); scrollTravel = 0; return }
        // Too short to be worth hiding the bar.
        guard bottom - top > scrollView.bounds.height * 0.35 else { return }
        if y >= bottom - 2, delta >= 0, collapsed, !scrollView.isTracking { setCollapsed(false); scrollTravel = 0; return }
        if (delta > 0) != (scrollTravel > 0) { scrollTravel = 0 }
        scrollTravel += delta
        if scrollTravel > 28, y > top + 40 { setCollapsed(true) }
        else if scrollTravel < -44 { setCollapsed(false) }
    }

    private func updateStatusBackdrop() {
        guard let tab = store.selected, let webView = tab.webView, webView === observedWebView, !(tab.isBlank) else {
            statusBackdrop.isHidden = true
            return
        }
        statusBackdrop.isHidden = false
        // The page's colour: its theme-color, else the colour WebKit shows past its edges
        // (the page background). Not the app's own background.
        statusBackdrop.backgroundColor = webView.themeColor ?? webView.underPageBackgroundColor ?? .clear
    }

    // MARK: Editing

    private func beginEditingUI() {
        guard !addressEditing else { return }
        addressEditing = true
        collapsed = false
        pill.isCollapsed = false
        let controller = suggestions ?? makeSuggestions()
        controller.update(text: "")
        controller.view.alpha = 0
        layoutSuggestions(frames())
        Design.spring(Design.barSpring) {
            controller.view.alpha = 1
            self.layoutBars()
        }
    }

    private func makeSuggestions() -> SuggestionsController {
        let controller = SuggestionsController(browser: browser)
        addChild(controller)
        view.insertSubview(controller.view, aboveSubview: statusBackdrop)
        controller.didMove(toParent: self)
        controller.onOpen = { [weak self] suggestion in
            guard let self else { return }
            self.pill.endEditing()
            SuggestionsController.open(suggestion, in: self.browser)
        }
        controller.onFind = { [weak self] text in
            guard let self else { return }
            self.pill.endEditing()
            FindOnPage.present(in: self.browser, query: text)
        }
        controller.onFill = { [weak self] text in self?.pill.fill(text) }
        controller.onTopHit = { [weak self] hit in
            self?.pill.offerCompletion(hit?.url, page: (hit?.picks ?? 0) >= SuggestionPicks.inlinePicks)
        }
        suggestions = controller
        return controller
    }

    private func endEditingUI() {
        guard addressEditing else { return }
        addressEditing = false
        let controller = suggestions
        Design.spring(Design.barSpring) {
            controller?.view.alpha = 0
            self.layoutBars()
        } completion: { _ in
            guard !self.addressEditing, let controller, controller === self.suggestions else { return }
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            self.suggestions = nil
        }
    }

    /// The keyboard is the page's (a form field, Find on Page): not the address field's, and
    /// no field of Kite's in this window has it, nor is a sheet or an alert over the browser.
    /// (WebKit's content view takes the focus for a form field; it isn't a text field.)
    private var pageHasFocus: Bool {
        guard let webView = observedWebView, browser.presentedViewController == nil else { return false }
        if webView.findInteraction?.isFindNavigatorVisible == true { return true }
        return FoldFocus.focusedTextInput(in: view.window) == nil
    }

    private func keyboardWillChange(_ note: Notification, hiding: Bool = false) {
        guard let info = note.userInfo, let window = view.window else { return }
        var height: CGFloat = 0
        if !hiding, let end = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
            let frame = window.screen.coordinateSpace.convert(end, to: view)
            height = max(0, view.bounds.maxY - frame.minY)
        }
        let forPage = height > 0 && !addressEditing && pageHasFocus
        guard height != keyboardHeight || forPage != pageKeyboard else { return }
        keyboardHeight = height
        pageKeyboard = forPage
        let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        UIView.animate(withDuration: duration, delay: 0, options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.layoutBars()
        }
    }

    // MARK: BrowserChrome

    func selectedTabDidChange(_ tab: Tab?) {
        guard isViewLoaded else { return }
        pill.show(tab: tab)
        pill.setLoading(tab?.isLoading ?? false, progress: tab?.progress ?? 0)
        updateNavigationButtons(tab)
        attach(tab?.webView)
        setCollapsed(false, animated: false)
        applyPrivateLook()
        updateStatusBackdrop()
    }

    func selectedTab(_ tab: Tab, changed: Tab.Change) {
        switch changed {
        case .url:
            pill.show(tab: tab)
                setCollapsed(false)
            updateStatusBackdrop()
        case .title:
            pill.show(tab: tab)
        case .progress:
            pill.setLoading(tab.isLoading, progress: tab.progress)
        case .loading:
            pill.setLoading(tab.isLoading, progress: tab.progress)
            pill.show(tab: tab)
            if !tab.isLoading {
                tab.webView?.scrollView.refreshControl?.endRefreshing()
                        updateStatusBackdrop()
            }
        case .navigation:
            // Commits, back/forward changes, and features' page state (Reader availability).
            updateNavigationButtons(tab)
                pill.show(tab: tab)
            updateStatusBackdrop()
        case .webView:
            attach(tab.webView)
            updateStatusBackdrop()
        default: break
        }
    }

    func storeDidChange(_ event: TabStore.Event) {
        switch event {
        case .modeChanged: applyPrivateLook()
        case .inserted(let tab, _):
            // A link opened in the background: the tabs button takes it in.
            if tab !== store.selected, tab.isPrivate == store.isPrivate { nudgeTabsButton() }
        default: break
        }
    }

    private func nudgeTabsButton() {
        let button = atBottom ? tabsButton : toolbarTabs
        guard button.window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        // A layer animation only: the button's frame stays the layout's.
        let pop = Design.highFrameRate(CASpringAnimation(perceptualDuration: 0.4, bounce: 0.3))
        pop.keyPath = "transform.scale"
        pop.fromValue = 1.16
        pop.toValue = 1
        button.layer.add(pop, forKey: "nudge")
    }

    func focusAddressBar() {
        if collapsed { setCollapsed(false, animated: false) }
        pill.beginEditing()
    }

    func showTabOverview() {
        if addressEditing { pill.endEditing() }
        Panels.showTabOverview(browser)
    }

    private func updateNavigationButtons(_ tab: Tab?) {
        let back = tab?.canGoBack ?? false
        backButton.button.isEnabled = back
        toolbarBack.isEnabled = back
        toolbarForward.isEnabled = tab?.canGoForward ?? false
        toolbarShare.isEnabled = !(tab?.isBlank ?? true)
    }

    // MARK: Private look

    private func applyPrivateLook() {
        let isPrivate = store.isPrivate
        view.overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        let tint: UIColor? = isPrivate ? Design.privateChrome.withAlphaComponent(0.78) : nil
        for glass in [pill.glass, backButton.glass, tabsButton.glass, cancelButton.glass, toolbar] where glass.tint != tint {
            glass.tint = tint
        }
        let accent = isPrivate ? Design.privateAccent : Design.accent
        view.tintColor = accent
        pill.setTint(accent)
    }

    // MARK: Preferences

    private func preferencesChanged(_ key: String?) {
        if key == Preferences.Key.addressBarAtBottom {
            let value = Preferences.shared.addressBarAtBottom
            guard value != atBottom else { return }
            if addressEditing { pill.endEditing() }
            atBottom = value
            collapsed = false
            pill.isCollapsed = false
            placePillContainer()
            UIView.performWithoutAnimation { layoutBars() }
        } else if key == Preferences.Key.showFullURL {
            pill.show(tab: store.selected)
        }
    }

    // MARK: Actions and menus

    private func goBack() {
        store.selected?.goBack()
    }

    private func share(from source: UIView?) {
        guard let tab = store.selected, !tab.isBlank else { return }
        Panels.share(tab, browser, source)
    }

    /// Long-press on back: the back list (Safari).
    private func backMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let webView = self?.store.selected?.webView else { completion([]); return }
            let items = webView.backForwardList.backList.reversed().prefix(15).map { item in
                UIAction(title: item.title?.isEmpty == false ? item.title! : (item.url.host ?? item.url.absoluteString)) { [weak webView] _ in
                    webView?.go(to: item)
                }
            }
            completion(items)
        }])
    }

    /// Long-press on tabs: Safari's menu.
    private func tabsMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.tabsMenuElements() ?? [])
        }])
    }

    private func tabsMenuElements() -> [UIMenuElement] {
        let store = self.store
        var elements: [UIMenuElement] = []
        let closed = RecentlyClosed.shared.entries(for: store)
        if !closed.isEmpty {
            var items: [UIMenuElement] = [UIAction(title: "Reopen Last Closed Tab", image: UIImage(systemName: "arrow.uturn.backward")) { _ in
                store.reopenClosedTab()
            }]
            items += closed.dropFirst().prefix(10).map { entry in
                UIAction(title: entry.title.isEmpty ? (entry.url?.host ?? "Tab") : entry.title) { _ in
                    let tab = store.open(entry.url, isPrivate: entry.isPrivate, select: false, title: entry.title)
                    tab.interactionState = entry.interactionState
                    store.select(tab)
                }
            }
            elements.append(UIMenu(title: "Recently Closed Tabs", image: UIImage(systemName: "clock.arrow.circlepath"), children: items))
        }
        var close: [UIMenuElement] = []
        // Close All keeps pinned tabs, so they aren't counted.
        let count = store.visibleTabs.filter { !$0.isPinned }.count
        if count > 1 {
            close.append(UIAction(title: "Close All \(count) Tabs", image: UIImage(systemName: "xmark.square"), attributes: .destructive) { [weak self] _ in
                self?.confirmCloseAll()
            })
        }
        if let tab = store.selected {
            close.append(UIAction(title: "Close This Tab", image: UIImage(systemName: "xmark"), attributes: .destructive) { _ in
                KiteHaptics.light()
                store.close(tab)
            })
        }
        if !close.isEmpty { elements.append(UIMenu(options: .displayInline, children: close)) }
        elements.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "New Private Tab", image: UIImage(systemName: "plus.square.fill.on.square.fill")) { [weak self] _ in
                self?.browser.newTab(focus: true, isPrivate: true)
            },
            UIAction(title: "New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                self?.browser.newTab(focus: true, isPrivate: false)
            },
        ]))
        return elements
    }

    private func confirmCloseAll() {
        let store = self.store
        let count = store.visibleTabs.filter { !$0.isPinned }.count
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Close All \(count) Tabs", style: .destructive) { _ in
            KiteHaptics.medium()
            store.closeAll(isPrivate: store.isPrivate)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = atBottom ? tabsButton : toolbarTabs
        browser.presentOnTop(sheet)
    }

    /// The page menu: a row of quick actions, Settings and the address bar layout, then the sections
    /// features register.
    private func pageMenuElements() -> [UIMenuElement] {
        guard let tab = store.selected else { return [] }
        let blank = tab.isBlank
        var quick: [UIMenuElement] = []
        if atBottom {
            let forward = UIAction(title: "Forward", image: UIImage(systemName: "chevron.forward")) { [weak tab] _ in tab?.goForward() }
            if !tab.canGoForward { forward.attributes = .disabled }
            quick.append(forward)
        }
        let share = UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            self?.share(from: self?.pill.menuButton)
        }
        if blank { share.attributes = .disabled }
        quick.append(share)
        let library = UIAction(title: "Bookmarks", image: UIImage(systemName: "book")) { [weak self] _ in
            self.map { Panels.showLibrary($0.browser) }
        }
        library.accessibilityIdentifier = "menu.library"
        quick.append(library)
        quick.append(UIAction(title: "New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
            self?.browser.newTab(focus: true)
        })
        let row = UIMenu(options: .displayInline, children: quick)
        row.preferredElementSize = .small
        var elements: [UIMenuElement] = [row]
        let layout = UIAction(title: atBottom ? "Show Top Address Bar" : "Show Bottom Address Bar",
                              image: UIImage(systemName: atBottom ? "rectangle.topthird.inset.filled" : "rectangle.bottomthird.inset.filled")) { _ in
            Preferences.shared.addressBarAtBottom.toggle()
        }
        let settings = UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { [weak self] _ in
            self.map { Panels.showSettings($0.browser) }
        }
        settings.accessibilityIdentifier = "menu.settings"
        layout.accessibilityIdentifier = "menu.addressBarLayout"
        // Right after the quick row, so next to the button however long the page's sections make the
        // menu (UIKit puts the first items nearest the button): Settings never needs a scroll to find.
        elements.append(UIMenu(options: .displayInline, children: [settings, layout]))
        elements += PageMenu.menu(for: tab, in: browser).children
        return elements
    }

    /// Long-press on the pill: Copy, Paste and Go (Safari).
    private func pillMenu() -> UIMenu? {
        guard let tab = store.selected else { return nil }
        var items: [UIMenuElement] = []
        if !tab.isBlank, let url = tab.url {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.url = url })
        }
        let pasteboard = UIPasteboard.general
        if pasteboard.hasURLs || pasteboard.hasStrings {
            items.append(UIAction(title: "Paste and Go", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                guard let self else { return }
                if let url = pasteboard.url { self.browser.navigate(url.absoluteString) }
                else if let text = pasteboard.string { self.browser.navigate(text) }
            })
        }
        if !tab.isBlank {
            items.append(UIAction(title: "Reload", image: UIImage(systemName: "arrow.clockwise")) { _ in tab.reload() })
        }
        return items.isEmpty ? nil : UIMenu(children: items)
    }

    // MARK: Gestures on the bar

    private enum PanMode { case none, tabs, overview }
    private var panMode = PanMode.none
    private var overviewTransition: TabOverviewTransition?

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer, !addressEditing else { return false }
        let velocity = pan.velocity(in: view)
        if abs(velocity.x) > abs(velocity.y) { return store.selected != nil }
        // Up on the bottom bar: tab overview.
        // Up on the bottom bar (or the top layout's toolbar): the tab overview.
        return velocity.y < 0 && pan.view === bottomContainer
    }

    @objc private func barPanned(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: view)
        let velocity = pan.velocity(in: view)
        switch pan.state {
        case .began:
            panMode = abs(velocity.x) > abs(velocity.y) ? .tabs : .overview
            if panMode == .tabs {
                if collapsed { setCollapsed(false) }
                swipe.begin()
            } else {
                // The page shrinks into its card under the finger (TabOverviewTransition).
                overviewTransition = TabOverviewController.presentInteractively(from: browser)
                if overviewTransition == nil { panMode = .none }
            }
        case .changed:
            switch panMode {
            case .tabs: swipe.update(translation: translation.x)
            case .overview: overviewTransition?.update(translation: translation)
            case .none: break
            }
        case .ended, .cancelled, .failed:
            switch panMode {
            case .tabs: swipe.end(translation: translation.x, velocity: velocity.x, cancelled: pan.state != .ended)
            case .overview:
                overviewTransition?.end(translation: translation, velocity: velocity, cancelled: pan.state != .ended)
                overviewTransition = nil
            case .none: break
            }
            panMode = .none
        default: break
        }
    }

    /// After a swipe ends (PhoneTabSwipe).
    func swipeDidFinish() {
        UIView.performWithoutAnimation { layoutBars() }
    }
}

/// A view that lets touches through where it has no subview (the chrome's root, over the page).
final class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
