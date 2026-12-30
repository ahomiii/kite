import UIKit

/// iPad (regular width) chrome, Safari's iPadOS 26 layout in Kite's look: glass capsules
/// floating over the top of the page (sidebar; back and forward; the centered address
/// field with the page menu, Reader and reload; share, new tab and all tabs) and, when
/// there is more than one tab, the tab bar under them. The page scrolls under them with
/// the system's soft scroll edge (before iOS 26: a blurred bar; private: deep slate). The
/// address field grows into the suggestions panel while editing. The sidebar slides in
/// from the left (pushing the page aside in wide windows, floating over it in narrow
/// ones). Nothing here outlives the chrome: tabs, selection and private mode are read
/// from the store, so the chrome can be rebuilt at any time (a window turning compact
/// and back, the iPhone Duo folding).
@MainActor
final class PadChrome: UIViewController, BrowserChrome {
    /// The toolbar row under the status bar: 8 above the 44 pt controls, 10 below; the tab
    /// bar's track under it, and the room it takes. Short windows (iPhone landscape) get
    /// Safari's slimmer bars: 4 above 36 pt controls, 6 below, a 30 pt track.
    struct Metrics: Equatable {
        var control: CGFloat, rowTop: CGFloat, toolbar: CGFloat, tabTrack: CGFloat, tabArea: CGFloat
        static let regular = Metrics(control: 44, rowTop: 8, toolbar: 62, tabTrack: 36, tabArea: 45)
        static let short = Metrics(control: 36, rowTop: 4, toolbar: 46, tabTrack: 30, tabArea: 36)
    }
    /// Below this height the row slims down and the bars hide while the page scrolls down.
    static let shortHeight: CGFloat = 500
    /// Outer margin of the controls and the tab bar.
    static let margin: CGFloat = 10
    /// The suggestions panel reaches this far around the field.
    static let panelOutset: CGFloat = 8

    unowned let browser: BrowserViewController
    private var store: TabStore { browser.store }

    /// The bars' views except the field (the scroll edge follows their shapes).
    private let toolbarLayer = PassthroughView()
    private let bar = PadChrome.barBackground()
    private let hairline = UIView()
    private var edgeInteraction: UIInteraction?
    /// Where the bar's own subviews go (a blur's content view before iOS 26).
    private var barContent: UIView { (bar as? UIVisualEffectView)?.contentView ?? bar }
    /// Windows whose sidebar is open: kept outside the chrome, so a window that turns
    /// compact and back (or a Duo folded and unfolded) gets its sidebar back.
    private static let sidebarOpen = NSHashTable<TabStore>.weakObjects()
    private let sidebarGlass = PadChrome.capsule()
    private let navGlass = PadChrome.capsule()
    private let actionsGlass = PadChrome.capsule()
    /// Behind the address field; grows into the suggestions panel while editing.
    private let fieldGlass = PadChrome.capsule(blurBefore26: true)
    /// Behind the open panel's list: glass alone leaves results hard to read over a busy page.
    private let panelSurface = UIView()
    private let sidebarButton = PadChrome.toolbarButton("sidebar.left", label: "Show Sidebar", id: "sidebarButton")
    private let backButton = PadChrome.toolbarButton("chevron.backward", label: "Back", id: "backButton")
    private let forwardButton = PadChrome.toolbarButton("chevron.forward", label: "Forward", id: "forwardButton")
    private let shareButton = PadChrome.toolbarButton("square.and.arrow.up", label: "Share", id: "shareButton")
    private let newTabButton = PadChrome.toolbarButton("plus", label: "New Tab", id: "newTabButton")
    private let tabsButton = PadChrome.toolbarButton("square.on.square", label: "Show All Tabs", id: "tabsButton")

    private let addressField = AddressField()
    private lazy var addressDrop = AddressBarDrop(isEditing: { [weak self] in self?.addressField.isEditing ?? true }) { [weak self] text in
        self?.browser.navigate(text)
    }
    private let pageMenuButton = PadChrome.fieldButton(PadChrome.pageMenuSymbol, label: "Page Menu", id: "pageMenuButton")
    private let readerButton = PadChrome.fieldButton("text.alignleft", label: "Show Reader", id: "readerButton")
    private let reloadButton = PadChrome.fieldButton("arrow.clockwise", label: "Reload", id: "reloadButton")

    private var tabBar: PadTabBar?
    private var showsTabBar = false
    private var showsForward = false
    /// Narrow windows: share collapses first (it stays in the page menu and the tab menus).
    /// False while the window is too narrow for the Share button; the page menu has Share… then.
    private(set) var showsShare = true
    private var sidebar: PadSidebar?
    private let dimView = UIView()
    private(set) var isSidebarOpen = false
    private let suggestions = PadSuggestionsView()
    private var isPanelOpen = false
    private let editingCatcher = UIView()
    private var didAppearOnce = false

    private var metrics: Metrics { isShort ? .short : .regular }
    private var isShort: Bool { view.bounds.height < Self.shortHeight }
    /// Short windows: the bars slid away while the page scrolls down (Safari on iPhone in
    /// landscape); the page's host stays at the top, and tapping it brings them back.
    private(set) var barsCollapsed = false
    private let collapsedHost = UIButton(type: .system)
    private var scrollObservation: NSKeyValueObservation?
    private weak var observedScrollView: UIScrollView?
    private var lastOffset: CGFloat = 0
    private var scrollTravel: CGFloat = 0

    init(browser: BrowserViewController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = PassthroughView() }

    // MARK: Building

    private static var pageMenuSymbol: String { UIImage(systemName: "text.page") != nil ? "text.page" : "doc.text" }

    private static func barBackground() -> UIView {
        if #available(iOS 26.0, *) { return UIView() }
        return Design.glassView()
    }

    /// A glass capsule (iOS 26: Liquid Glass that reacts to touch). Before iOS 26 the
    /// controls sit directly on the bar, as in Safari then; the field's panel gets a blur.
    private static func capsule(blurBefore26: Bool = false) -> UIVisualEffectView {
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = true
            let view = UIVisualEffectView(effect: glass)
            view.layer.cornerCurve = .continuous
            return view
        }
        let view = UIVisualEffectView(effect: blurBefore26 ? UIBlurEffect(style: .systemChromeMaterial) : nil)
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        return view
    }

    private static func toolbarButton(_ symbol: String, label: String, id: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(Design.symbol(symbol, size: 18, weight: .medium), for: .normal)
        button.tintColor = Design.textPrimary
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        button.isPointerInteractionEnabled = true
        button.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .highlight(UITargetedPreview(view: button)),
                           shape: .roundedRect(button.frame.insetBy(dx: 2, dy: 2), radius: button.bounds.height / 2))
        }
        return button
    }

    private static func fieldButton(_ symbol: String, label: String, id: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(Design.symbol(symbol, size: 15, weight: .medium), for: .normal)
        button.tintColor = Design.textPrimary
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        button.isPointerInteractionEnabled = true
        button.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .highlight(UITargetedPreview(view: button)),
                           shape: .roundedRect(button.frame.insetBy(dx: 2, dy: 2), radius: button.bounds.height / 2))
        }
        return button
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        bar.accessibilityIdentifier = "padToolbar"
        bar.isUserInteractionEnabled = true
        toolbarLayer.addSubview(bar)
        hairline.backgroundColor = Design.hairline
        barContent.addSubview(hairline)

        editingCatcher.isHidden = true
        editingCatcher.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(catcherTapped)))
        view.addSubview(editingCatcher)

        view.addSubview(toolbarLayer)
        for glass in [sidebarGlass, navGlass, actionsGlass] { toolbarLayer.addSubview(glass) }
        view.addSubview(fieldGlass)
        if #available(iOS 26.0, *) {
            let interaction = UIScrollEdgeElementContainerInteraction()
            interaction.edge = .top
            toolbarLayer.addInteraction(interaction)
            edgeInteraction = interaction
        }
        sidebarGlass.contentView.addSubview(sidebarButton)
        navGlass.contentView.addSubview(backButton)
        navGlass.contentView.addSubview(forwardButton)
        for button in [shareButton, newTabButton, tabsButton] { actionsGlass.contentView.addSubview(button) }
        sidebarButton.addTarget(self, action: #selector(sidebarTapped), for: .touchUpInside)
        backButton.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        forwardButton.addTarget(self, action: #selector(forwardTapped), for: .touchUpInside)
        shareButton.addTarget(self, action: #selector(shareTapped), for: .touchUpInside)
        newTabButton.addTarget(self, action: #selector(newTabTapped), for: .touchUpInside)
        tabsButton.addTarget(self, action: #selector(tabsTapped), for: .touchUpInside)
        backButton.menu = historyMenu(forward: false)
        forwardButton.menu = historyMenu(forward: true)
        newTabButton.menu = newTabMenu()
        tabsButton.menu = tabsMenu()
        forwardButton.alpha = 0

        // The field: a capsule (its fill clipped round) on the glass; the suggestions
        // list under it inside the same glass.
        panelSurface.backgroundColor = Design.padPanel
        panelSurface.layer.cornerCurve = .continuous
        panelSurface.isUserInteractionEnabled = false
        panelSurface.alpha = 0
        fieldGlass.contentView.addSubview(panelSurface)
        fieldGlass.contentView.addSubview(suggestions)
        fieldGlass.contentView.addSubview(addressField)
        addressField.layer.cornerCurve = .continuous
        addressField.clipsToBounds = true
        for button in [pageMenuButton, readerButton, reloadButton] { addressField.addSubview(button) }
        pageMenuButton.showsMenuAsPrimaryAction = true
        pageMenuButton.menu = pageMenu()
        readerButton.addTarget(self, action: #selector(readerTapped), for: .touchUpInside)
        readerButton.isHidden = true
        reloadButton.addTarget(self, action: #selector(reloadTapped), for: .touchUpInside)
        ReloadOptions.attach(to: reloadButton, in: browser)   // long press: without blockers, from origin
        addressField.addInteraction(UIDropInteraction(delegate: addressDrop))
        suggestions.alpha = 0
        suggestions.onPick = { [weak self] suggestion in self?.open(suggestion) }
        suggestions.onResize = { [weak self] in self?.suggestionsResized() }

        addressField.onSubmit = { [weak self] text in self?.submit(text) }
        addressField.onBeginEditing = { [weak self] in self?.beginEditing() }
        addressField.onEndEditing = { [weak self] in self?.endEditing() }
        addressField.onTextChange = { [weak self] text in
            guard let self else { return }
            self.suggestions.update(text: text, store: self.store)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged),
                                               name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        collapsedHost.titleLabel?.font = Design.font(.footnote, weight: .semibold)
        collapsedHost.tintColor = Design.textPrimary
        collapsedHost.accessibilityIdentifier = "collapsedHost"
        collapsedHost.accessibilityHint = "Shows the toolbar"
        collapsedHost.alpha = 0
        collapsedHost.isHidden = true
        collapsedHost.addAction(UIAction { [weak self] _ in self?.setBarsCollapsed(false) }, for: .touchUpInside)
        toolbarLayer.addSubview(collapsedHost)

        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.18)
        dimView.alpha = 0
        dimView.isHidden = true
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(sidebarTapped)))
        view.addSubview(dimView)

        applyMode(animated: false)
        updateTabBar(animated: false)
        updateNavigationButtons(store.selected, animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        browser.updateWindowTitle()
        if !didAppearOnce {
            didAppearOnce = true
            #if DEBUG
            PadDemo.apply(to: self)
            #endif
            if Self.sidebarOpen.contains(store) { setSidebar(open: true, animated: false) }
        }
        if !addressField.isEditing { browser.becomeFirstResponder() }
    }

    /// Leaving (the window became compact: the phone chrome takes over): give the page
    /// back its full frame and insets.
    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        guard parent == nil else { return }
        addressField.endEditing()
        browser.pageContainer.frame = browser.view.bounds
        let scrollView = store.selected?.webView?.scrollView
        let wasAtTop = scrollView.map { $0.contentOffset.y <= max(1, -$0.adjustedContentInset.top + 1) } ?? false
        browser.additionalSafeAreaInsets = .zero
        if wasAtTop, let scrollView {
            // Once the next chrome set its insets: still at the top.
            DispatchQueue.main.async { scrollView.contentOffset.y = -scrollView.adjustedContentInset.top }
        }
    }

    // MARK: Layout

    /// The window's own safe area (status bar, home indicator), without the inset this
    /// chrome adds for its bars.
    private var systemInsets: UIEdgeInsets {
        let safe = browser.view.safeAreaInsets, added = browser.additionalSafeAreaInsets
        return UIEdgeInsets(top: max(0, safe.top - added.top), left: max(0, safe.left - added.left),
                            bottom: max(0, safe.bottom - added.bottom), right: max(0, safe.right - added.right))
    }

    /// Whether the open sidebar pushes the page aside (wide window) or floats over it.
    private var sidebarPushes: Bool { view.bounds.width - PadSidebar.width >= 760 }

    private var barTopInset: CGFloat { metrics.toolbar + (showsTabBar ? metrics.tabArea : 0) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutChrome()
        updateScrollObservation()
    }

    /// The address field's idle frame (view coordinates) and the suggestions panel's.
    private var fieldFrame = CGRect.zero

    private func layoutChrome() {
        let bounds = view.bounds
        let system = systemInsets
        let pushes = isSidebarOpen && sidebarPushes
        let sidebarFrame = CGRect(x: system.left + 8, y: system.top + 8, width: PadSidebar.width,
                                  height: bounds.height - system.top - 8 - max(system.bottom, 8))
        let contentX = pushes ? sidebarFrame.maxX + 8 : 0

        // Page area: pushed aside by the sidebar in wide windows.
        let pageFrame = CGRect(x: contentX, y: 0, width: bounds.width - contentX, height: bounds.height)
        if browser.pageContainer.frame != pageFrame { browser.pageContainer.frame = pageFrame }

        // The scroll edge reaches as far down as this container: the bars, not the window
        // (collapsed: just the host line).
        let metrics = self.metrics
        let collapsed = barsCollapsed && isShort
        let expandedHeight = system.top + barTopInset
        let barHeight = collapsed ? system.top + 24 : expandedHeight
        let lift = collapsed ? expandedHeight : 0
        toolbarLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        bar.frame = CGRect(x: contentX, y: 0, width: bounds.width - contentX, height: barHeight)
        let scale = view.window?.screen.scale ?? 2
        hairline.frame = CGRect(x: 0, y: barHeight - 1 / scale, width: bar.bounds.width, height: 1 / scale)

        // Toolbar row (view coordinates). Room for the window controls (iPadOS 26 windows).
        let size = metrics.control
        let rowY = system.top + metrics.rowTop - lift
        let controls = contentX == 0 ? PadSidebar.windowControlsInset(of: view).left : 0
        var x = contentX + max(contentX == 0 ? system.left : 0, controls) + Self.margin
        sidebarGlass.isHidden = pushes
        if !pushes {
            sidebarGlass.frame = CGRect(x: x, y: rowY, width: size, height: size)
            sidebarButton.frame = sidebarGlass.bounds
            x = sidebarGlass.frame.maxX + Self.margin
        }
        navGlass.frame = CGRect(x: x, y: rowY, width: showsForward ? 2 * size : size, height: size)
        backButton.frame = CGRect(x: 0, y: 0, width: size, height: size)
        forwardButton.frame = CGRect(x: size, y: 0, width: size, height: size)
        let leftEdge = navGlass.frame.maxX

        let right = bounds.width - system.right - Self.margin
        let gap: CGFloat = 12
        let width = bounds.width - contentX
        // Share collapses first when the field would get narrower than this (counted with
        // forward showing, so share doesn't come and go with it).
        let minField: CGFloat = 300
        showsShare = right - 3 * size - (navGlass.frame.minX + 2 * size) - 2 * gap >= minField
        let actions = showsShare ? [shareButton, newTabButton, tabsButton] : [newTabButton, tabsButton]
        shareButton.isHidden = !showsShare
        actionsGlass.frame = CGRect(x: right - CGFloat(actions.count) * size, y: rowY, width: CGFloat(actions.count) * size, height: size)
        for (index, button) in actions.enumerated() {
            button.frame = CGRect(x: CGFloat(index) * size, y: 0, width: size, height: size)
        }
        let rightEdge = actionsGlass.frame.minX

        // The field: centered in the bar, as wide as Safari's, never touching the groups.
        let desired = min(620, max(320, width * 0.44))
        let fieldWidth = max(160, min(desired, rightEdge - leftEdge - 2 * gap))
        var fieldX = contentX + (width - fieldWidth) / 2
        fieldX = min(max(fieldX, leftEdge + gap), rightEdge - gap - fieldWidth)
        fieldFrame = CGRect(x: fieldX, y: rowY, width: fieldWidth, height: size)
        for glass in [sidebarGlass, navGlass, actionsGlass] { glass.layer.cornerRadius = size / 2 }
        for group in [sidebarGlass, navGlass, actionsGlass, fieldGlass] { group.alpha = collapsed ? 0 : 1 }
        addressField.layer.cornerRadius = size / 2
        layoutField()
        collapsedHost.frame = CGRect(x: contentX + width / 4, y: system.top, width: width / 2, height: 24)
        collapsedHost.alpha = collapsed ? 1 : 0
        if collapsed { collapsedHost.isHidden = false }

        // Tab bar.
        if let tabBar {
            let left = max(contentX == 0 ? system.left : 0, 0) + Self.margin
            tabBar.frame = CGRect(x: left, y: system.top + metrics.toolbar - lift,
                                  width: bar.bounds.width - left - system.right - Self.margin, height: metrics.tabTrack)
            tabBar.alpha = showsTabBar && !collapsed ? 1 : 0
            tabBar.transform = showsTabBar || PadMotion.reduced ? .identity : CGAffineTransform(translationX: 0, y: -8)
            if showsTabBar { tabBar.isHidden = false }
        }

        // Sidebar and the dim behind a floating one.
        if let sidebar {
            sidebar.view.frame = isSidebarOpen ? sidebarFrame : sidebarFrame.offsetBy(dx: -(sidebarFrame.maxX + 24), dy: 0)
            sidebar.isOverlay = !sidebarPushes
        }
        dimView.frame = bounds
        editingCatcher.frame = bounds

        // The page fills the window under a status column (Safari on the Duo's inner
        // display): only the controls above stay clear of it.
        let column = Self.statusColumn(in: view.window, system: system)
        let inset = UIEdgeInsets(top: barTopInset, left: -column.left, bottom: 0, right: -column.right)
        if browser.additionalSafeAreaInsets != inset {
            // A page scrolled to the top stays at the top (tab bar shown / hidden, the
            // phone chrome handing over): otherwise its top slides under the bars.
            let scrollView = store.selected?.webView?.scrollView
            let wasAtTop = scrollView.map { $0.contentOffset.y <= max(1, -$0.adjustedContentInset.top + 1) } ?? false
            browser.additionalSafeAreaInsets = inset
            if wasAtTop, let scrollView {
                // WebKit updates the scroll view's insets on its next layout: aim at the new
                // safe area directly, and again once WebKit caught up.
                let top = -(scrollView.contentInset.top + browser.view.safeAreaInsets.top)
                scrollView.contentOffset.y = top
                DispatchQueue.main.async { scrollView.contentOffset.y = -scrollView.adjustedContentInset.top }
            }
        }
    }

    /// A display that keeps its clock and status in a column at a top corner (the iPhone
    /// Duo, 84 x 120 pt at the top right of the inner display) reports a safe area down that
    /// whole side, though nothing is there below the corner. The side inset that comes only
    /// from such a column, which the page can ignore; zero elsewhere (a notch or the Dynamic
    /// Island beside a landscape page is a real inset).
    static func statusColumn(in window: UIWindow?, system: UIEdgeInsets) -> (left: CGFloat, right: CGFloat) {
        guard let window, window.traitCollection.userInterfaceIdiom == .phone, system.top < 1 else { return (0, 0) }
        let bounds = window.bounds
        if #available(iOS 27.1, *) {
            var left: CGFloat = 0, right: CGFloat = 0
            for region in window.reservedRegions(kind: .occlusion) where region.frame.minY < 1 && region.frame.maxY < bounds.height / 3 {
                if region.frame.maxX >= bounds.width - 1, abs(region.frame.width - system.right) < 1 { right = system.right }
                if region.frame.minX <= 1, abs(region.frame.width - system.left) < 1 { left = system.left }
            }
            return (left, right)
        }
        // Without reserved regions: a side inset on one side only, and none at the top.
        if system.left < 1, system.right > 0 { return (0, system.right) }
        if system.right < 1, system.left > 0 { return (system.left, 0) }
        return (0, 0)
    }

    /// The field in its capsule, or (editing) the panel around it with the suggestions.
    private func layoutField() {
        let bounds = view.bounds
        let size = metrics.control
        let outset = Self.panelOutset
        guard isPanelOpen else {
            fieldGlass.frame = fieldFrame
            fieldGlass.layer.cornerRadius = size / 2
            panelSurface.frame = fieldGlass.bounds
            panelSurface.layer.cornerRadius = size / 2
            addressField.frame = CGRect(x: 0, y: 0, width: fieldFrame.width, height: size)
            suggestions.frame = CGRect(x: 0, y: size, width: fieldFrame.width, height: suggestions.frame.height)
            layoutFieldButtons()
            return
        }
        let panelWidth = min(max(fieldFrame.width + 2 * outset, min(680, bounds.width * 0.75)), bounds.width - 24)
        let panelX = min(max(fieldFrame.midX - panelWidth / 2, 12), bounds.width - 12 - panelWidth)
        let top = fieldFrame.minY - outset
        let maxList = bounds.height - top - size - 2 * outset - max(systemInsets.bottom, 16) - keyboardOverlap
        let list = suggestions.isEmpty ? 0 : suggestions.fittingHeight(max(120, maxList))
        fieldGlass.frame = CGRect(x: panelX, y: top, width: panelWidth, height: size + 2 * outset + list)
        fieldGlass.layer.cornerRadius = size / 2 + outset
        panelSurface.frame = fieldGlass.bounds
        panelSurface.layer.cornerRadius = size / 2 + outset
        addressField.frame = CGRect(x: outset, y: outset, width: panelWidth - 2 * outset, height: size)
        suggestions.frame = CGRect(x: 0, y: size + outset + 4, width: panelWidth, height: max(0, list - 4))
        layoutFieldButtons()
    }

    private func layoutFieldButtons() {
        let height = addressField.bounds.height
        let size = min(36, height - 4)
        let y = (height - size) / 2
        pageMenuButton.frame = CGRect(x: 4, y: y, width: size, height: size)
        readerButton.frame = CGRect(x: pageMenuButton.frame.maxX - 4, y: y, width: size, height: size)
        reloadButton.frame = CGRect(x: addressField.bounds.width - size - 4, y: y, width: size, height: size)
        let left = readerButton.isHidden ? pageMenuButton.frame.maxX : readerButton.frame.maxX
        addressField.idleInsets = UIEdgeInsets(top: 0, left: left + 2, bottom: 0, right: size + 8)
    }

    /// How much of the window the software keyboard covers (none with a hardware keyboard).
    private var keyboardOverlap: CGFloat {
        let guide = view.keyboardLayoutGuide.layoutFrame
        return guide.height > 60 ? guide.height : 0
    }

    // MARK: BrowserChrome

    func selectedTabDidChange(_ tab: Tab?) {
        guard isViewLoaded else { return }
        addressField.show(tab: tab)
        addressField.setProgress(tab?.isLoading == true ? (tab?.webView?.estimatedProgress ?? 0) : 1, loading: tab?.isLoading ?? false)
        updateNavigationButtons(tab, animated: true)
        updateLoadingButton(tab)
        updateReader(tab)
        updateScrollEdge()
        updateScrollObservation()
        setBarsCollapsed(false)
        settleAtTop()
        browser.updateWindowTitle()
        if !addressField.isEditing, view.window != nil { browser.becomeFirstResponder() }
    }

    /// A page at (or above) its top goes just below the bars: WebKit puts a page it loads
    /// or restores in the background at offset 0, under the bars, and one left at the top
    /// before the tab bar came or went sits half under it.
    private func settleAtTop() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let scrollView = self.store.selected?.webView?.scrollView,
                  !scrollView.isTracking, !scrollView.isDecelerating,
                  scrollView.refreshControl?.isRefreshing != true else { return }
            let top = -scrollView.adjustedContentInset.top
            if scrollView.contentOffset.y <= 0, scrollView.contentOffset.y != top {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: top), animated: false)
            }
        }
    }

    /// The scroll edge under the bars follows the page on screen (the web view, or the
    /// start page's list).
    private func updateScrollEdge() {
        guard #available(iOS 26.0, *), let interaction = edgeInteraction as? UIScrollEdgeElementContainerInteraction else { return }
        let tab = store.selected
        if let tab, !(tab.isBlank && !tab.hasWebView), let webView = tab.webView { PullToRefresh.attach(to: webView) }
        var scrollView: UIScrollView? = tab.flatMap { $0.isBlank && !$0.hasWebView ? nil : $0.webView?.scrollView }
        if scrollView == nil, let page = browser.startPage?.view {
            var queue = [page]
            while scrollView == nil, !queue.isEmpty {
                let next = queue.removeFirst()
                if let found = next as? UIScrollView { scrollView = found } else { queue += next.subviews }
            }
        }
        guard interaction.scrollView !== scrollView else { return }
        // Soft, as Safari's (UIKit picks the dimmed hard style on iPad).
        scrollView?.topEdgeEffect.style = .soft
        interaction.scrollView = scrollView
    }

    // MARK: Collapsing (short windows)

    /// Short windows follow the page's scrolling (KVO, frame math only); others don't.
    private func updateScrollObservation() {
        let scrollView = isShort ? store.selected?.webView?.scrollView : nil
        guard scrollView !== observedScrollView || (scrollView == nil) != (scrollObservation == nil) else { return }
        scrollObservation = nil
        observedScrollView = scrollView
        if barsCollapsed { setBarsCollapsed(false, animated: false) }
        guard let scrollView else { return }
        lastOffset = scrollView.contentOffset.y
        scrollTravel = 0
        scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated { self?.scrolled(scrollView) }
        }
    }

    /// As the phone chrome: down a little hides the bars, up a little (or the top, or the
    /// end of the page) brings them back.
    private func scrolled(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        let delta = y - lastOffset
        lastOffset = y
        guard !addressField.isEditing, !isSidebarOpen, scrollView.isTracking || scrollView.isDecelerating else { return }
        let top = -scrollView.adjustedContentInset.top
        let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        if y <= top + 2 { setBarsCollapsed(false); scrollTravel = 0; return }
        guard bottom - top > scrollView.bounds.height * 0.35 else { return }
        if y >= bottom - 2, delta >= 0, barsCollapsed, !scrollView.isTracking { setBarsCollapsed(false); scrollTravel = 0; return }
        if (delta > 0) != (scrollTravel > 0) { scrollTravel = 0 }
        scrollTravel += delta
        if scrollTravel > 28, y > top + 40 { setBarsCollapsed(true) }
        else if scrollTravel < -44 { setBarsCollapsed(false) }
    }

    /// The page's insets stay as they are, so collapsing never relayouts the page.
    func setBarsCollapsed(_ collapsed: Bool, animated: Bool = true) {
        guard collapsed != barsCollapsed, !collapsed || (isShort && !addressField.isEditing) else { return }
        barsCollapsed = collapsed
        collapsedHost.setTitle(store.selected.map { Tab.addressText(for: $0.url, fullURL: false) }, for: .normal)
        PadMotion.animate(PadMotion.sidebar, animated: animated, in: view) {
            self.layoutChrome()
        } completion: { _ in
            if !self.barsCollapsed { self.collapsedHost.isHidden = true }
        }
    }

    func selectedTab(_ tab: Tab, changed: Tab.Change) {
        switch changed {
        case .url:
            addressField.show(tab: tab)
            updateReader(tab)
            setBarsCollapsed(false)
            settleAtTop()
            browser.updateWindowTitle()
        case .title:
            addressField.show(tab: tab)
            browser.updateWindowTitle()
        case .progress:
            addressField.setProgress(tab.webView?.estimatedProgress ?? 0, loading: tab.isLoading)
        case .loading:
            addressField.setProgress(tab.webView?.estimatedProgress ?? 0, loading: tab.isLoading)
            updateLoadingButton(tab)
            updateReader(tab)
            if !tab.isLoading { tab.webView?.scrollView.refreshControl?.endRefreshing() }
            settleAtTop()
        case .navigation, .webView:
            updateNavigationButtons(tab, animated: true)
            updateLoadingButton(tab)
            updateScrollEdge()
            updateScrollObservation()
        default: break
        }
    }

    func storeDidChange(_ event: TabStore.Event) {
        guard isViewLoaded else { return }
        switch event {
        case .inserted, .removed, .moved:
            updateTabBar(animated: true)
            tabBar?.reload(animated: true)
            sidebar?.refreshGroups()
        case .reset, .modeChanged:
            applyMode(animated: true)
            updateTabBar(animated: false)
            tabBar?.reload(animated: false)
            sidebar?.refreshGroups()
        case .selected:
            tabBar?.selectionChanged()
        case .tab(let tab, let change):
            if change != .progress { tabBar?.tabChanged(tab, change) }
        }
    }

    func focusAddressBar() {
        guard isViewLoaded else { return }
        addressField.beginEditing()
    }

    func showTabOverview() {
        addressField.endEditing()
        Panels.showTabOverview(browser)
    }

    // MARK: State

    /// Back is always there (dimmed when there is nothing to go back to); forward joins it
    /// in the same capsule only while there is somewhere to go (Safari).
    private func updateNavigationButtons(_ tab: Tab?, animated: Bool) {
        backButton.isEnabled = tab?.canGoBack ?? false
        forwardButton.isEnabled = tab?.canGoForward ?? false
        shareButton.isEnabled = tab.map { !$0.isBlank } ?? false
        let forward = tab?.canGoForward ?? false
        guard forward != showsForward else { return }
        showsForward = forward
        PadMotion.animate(PadMotion.layout, animated: animated, in: view) {
            self.forwardButton.alpha = forward ? 1 : 0
            self.layoutChrome()
        }
    }

    private func updateLoadingButton(_ tab: Tab?) {
        let loading = tab?.isLoading ?? false
        reloadButton.setImage(Design.symbol(loading ? "xmark" : "arrow.clockwise", size: 15, weight: .medium), for: .normal)
        reloadButton.accessibilityLabel = loading ? "Stop" : "Reload"
        reloadButton.isHidden = tab?.isBlank ?? true
        pageMenuButton.isHidden = tab?.isBlank ?? true
    }

    private func updateReader(_ tab: Tab?) {
        let available = tab.map { !$0.isBlank && Panels.readerAvailable($0) } ?? false
        guard readerButton.isHidden == available else { return }
        readerButton.isHidden = !available
        layoutFieldButtons()
        addressField.setNeedsLayout()
    }

    /// Private browsing: the bar turns deep slate, the controls dark glass with the violet accent.
    private func applyMode(animated: Bool) {
        let isPrivate = store.isPrivate
        let style: UIUserInterfaceStyle = isPrivate ? .dark : .unspecified
        let change = {
            if #available(iOS 26.0, *) { self.bar.backgroundColor = isPrivate ? Design.privateChrome : nil }
            for view in [self.bar, self.sidebarGlass, self.navGlass, self.actionsGlass, self.fieldGlass] {
                view.overrideUserInterfaceStyle = style
            }
            self.view.tintColor = isPrivate ? Design.privateAccent : Design.accent
            self.addressField.progressView.progressTintColor = isPrivate ? Design.privateAccent : Design.accent
        }
        if animated && view.window != nil {
            UIView.transition(with: view, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction], animations: change)
        } else {
            change()
        }
        addressField.textField.placeholder = isPrivate ? "Search or enter website name (Private)" : "Search or enter website name"
    }

    /// The tab bar shows when the window has more than one tab (Safari); the bar grows
    /// and the tabs fade in under the toolbar.
    private func updateTabBar(animated: Bool) {
        let wants = store.visibleTabs.count > 1
        if wants, tabBar == nil {
            let tabBar = PadTabBar(browser: browser)
            tabBar.alpha = 0
            barContent.addSubview(tabBar)
            self.tabBar = tabBar
            layoutChrome()
            tabBar.isHidden = true
        }
        guard wants != showsTabBar else { return }
        showsTabBar = wants
        let hide = { (_: Bool) in if !self.showsTabBar { self.tabBar?.isHidden = true } }
        PadMotion.animate(PadMotion.layout, animated: animated, in: view, {
            self.layoutChrome()
            self.browser.view.layoutIfNeeded()
        }, completion: hide)
    }

    // MARK: Address field

    private func beginEditing() {
        setBarsCollapsed(false)
        WebEngine.shared.prepareSpareWebView(isPrivate: store.isPrivate)
        editingCatcher.isHidden = false
        view.bringSubviewToFront(fieldGlass)
        suggestions.update(text: "", store: store)
        setPanel(open: true)
    }

    private func endEditing() {
        suggestions.clear()
        editingCatcher.isHidden = true
        addressField.show(tab: store.selected)
        setPanel(open: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.addressField.isEditing, self.view.window != nil else { return }
            self.browser.becomeFirstResponder()
        }
    }

    /// The field grows into the panel (wider, the list fading in under it) and back.
    private func setPanel(open: Bool) {
        guard open != isPanelOpen else { return }
        isPanelOpen = open
        PadMotion.animate(PadMotion.field, in: view) {
            for button in [self.pageMenuButton, self.readerButton, self.reloadButton] { button.alpha = open ? 0 : 1 }
            self.suggestions.alpha = open ? 1 : 0
            self.panelSurface.alpha = open ? 1 : 0
            self.layoutField()
            self.addressField.layoutIfNeeded()
        }
    }

    /// Results arrived: the panel takes their height.
    private func suggestionsResized() {
        guard isPanelOpen else { return }
        PadMotion.animate(PadMotion.quick, in: view) { self.layoutField() }
    }

    private func submit(_ text: String) {
        if let suggestion = suggestions.highlightedSuggestion { open(suggestion); return }
        browser.navigate(text)
    }

    private func open(_ suggestion: Suggestion) {
        addressField.endEditing()
        switch suggestion.kind {
        case .search:
            browser.navigate(suggestion.query ?? suggestion.title)
        case .openTab:
            if let id = suggestion.tabID, let tab = store.tab(id: id) {
                let current = store.selected
                store.select(tab)
                if let current, current !== tab, current.isBlank, !current.hasWebView { store.close(current) }
            } else if let url = suggestion.url {
                browser.navigate(url.absoluteString)
            }
        default:
            if let url = suggestion.url { browser.navigate(url.absoluteString) }
            else { browser.navigate(suggestion.query ?? suggestion.title) }
        }
    }

    @objc private func catcherTapped() { addressField.endEditing() }

    #if DEBUG
    /// Screenshots: the field focused with `text` typed.
    func demoType(_ text: String) {
        addressField.beginEditing()
        guard !text.isEmpty else { return }
        addressField.textField.text = text
        addressField.onTextChange?(text)
    }
    #endif

    // MARK: Keyboard (while the address field is focused)

    override var keyCommands: [UIKeyCommand]? {
        guard addressField.isEditing else { return nil }
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapePressed))
        let up = UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(upPressed))
        let down = UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(downPressed))
        for command in [escape, up, down] { command.wantsPriorityOverSystemBehavior = true }
        return suggestions.isEmpty ? [escape] : [escape, up, down]
    }

    @objc private func escapePressed() { addressField.endEditing() }

    @objc private func keyboardChanged() { if isPanelOpen { layoutField() } }

    /// Esc also when the text field passes it up instead of the key command firing.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if addressField.isEditing, presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
            addressField.endEditing()
            return
        }
        super.pressesBegan(presses, with: event)
    }
    @objc private func upPressed() { suggestions.moveHighlight(by: -1) }
    @objc private func downPressed() { suggestions.moveHighlight(by: 1) }

    // MARK: Sidebar

    func setSidebar(open: Bool, animated: Bool = true) {
        guard open != isSidebarOpen else { return }
        if open { setBarsCollapsed(false, animated: animated) }
        if open, sidebar == nil {
            let sidebar = PadSidebar(browser: browser)
            sidebar.onClose = { [weak self] in self?.setSidebar(open: false) }
            addChild(sidebar)
            view.addSubview(sidebar.view)
            sidebar.didMove(toParent: self)
            self.sidebar = sidebar
            isSidebarOpen = false
            layoutChrome()   // starts off screen
        }
        if open { sidebar?.reload() }
        addressField.endEditing()
        isSidebarOpen = open
        if open { Self.sidebarOpen.add(store) } else { Self.sidebarOpen.remove(store) }
        sidebarButton.accessibilityLabel = open ? "Hide Sidebar" : "Show Sidebar"
        let floats = !sidebarPushes
        dimView.isHidden = false
        if let sidebar { view.bringSubviewToFront(dimView); view.bringSubviewToFront(sidebar.view) }
        // Reduce Motion: the sidebar fades in place instead of sliding.
        let fades = PadMotion.reduced
        if fades, open { sidebar?.view.alpha = 0 }
        PadMotion.animate(PadMotion.sidebar, animated: animated, in: view, {
            self.dimView.alpha = open && floats ? 1 : 0
            if fades { self.sidebar?.view.alpha = open ? 1 : 0 }
            self.layoutChrome()
            self.browser.view.layoutIfNeeded()
        }, completion: { _ in
            self.dimView.isHidden = !(self.isSidebarOpen && floats)
            self.sidebar?.view.alpha = 1
        })
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { _ in
            self.dimView.alpha = self.isSidebarOpen && !self.sidebarPushes ? 1 : 0
            self.dimView.isHidden = !(self.isSidebarOpen && !self.sidebarPushes)
        }
    }

    // MARK: Actions

    @objc private func sidebarTapped() { setSidebar(open: !isSidebarOpen) }
    @objc private func backTapped() { store.selected?.goBack() }
    @objc private func forwardTapped() { store.selected?.goForward() }
    @objc private func shareTapped() { if let tab = store.selected { Panels.share(tab, browser, showsShare ? shareButton : pageMenuButton) } }
    @objc private func newTabTapped() { browser.newTab() }
    @objc private func tabsTapped() { showTabOverview() }
    @objc private func readerTapped() { Panels.reader(browser) }

    @objc private func reloadTapped() {
        guard let tab = store.selected else { return }
        if tab.isLoading { tab.stop() } else { tab.reload() }
    }

    // MARK: Menus

    /// Long-press on back / forward: the history in that direction.
    private func historyMenu(forward: Bool) -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let webView = self?.store.selected?.webView else { completion([]); return }
            let list = forward ? webView.backForwardList.forwardList : webView.backForwardList.backList.reversed()
            completion(list.prefix(20).map { item in
                let title = item.title?.isEmpty == false ? item.title! : (item.url.host ?? item.url.absoluteString)
                return UIAction(title: title, subtitle: item.url.host) { [weak webView] _ in webView?.go(to: item) }
            })
        }])
    }

    /// Long-press on +: new tab / private tab / window, and recently closed tabs.
    private func newTabMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            let browser = self.browser, store = self.store
            var items: [UIMenuElement] = [
                UIAction(title: "New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in browser.newTab(isPrivate: false) },
                UIAction(title: "New Private Tab", image: UIImage(systemName: "hand.raised")) { _ in browser.newTab(isPrivate: true) },
            ]
            if UIApplication.shared.supportsMultipleScenes {
                items.append(UIAction(title: "New Window", image: UIImage(systemName: "macwindow.badge.plus")) { _ in browser.newWindow() })
            }
            let closed = RecentlyClosed.shared.entries(for: store).prefix(10)
            var menus: [UIMenuElement] = [UIMenu(options: .displayInline, children: items)]
            if !closed.isEmpty {
                let reopen = closed.enumerated().map { offset, entry -> UIAction in
                    let title = entry.title.isEmpty ? (entry.url?.host ?? "Tab") : entry.title
                    return UIAction(title: title, subtitle: entry.url?.host,
                                    image: TabIcons.icon(url: entry.url, title: entry.title, size: 18)) { _ in
                        if offset == 0 { store.reopenClosedTab(); return }
                        let tab = store.open(entry.url, isPrivate: entry.isPrivate, select: false, title: entry.title)
                        tab.interactionState = entry.interactionState
                        store.move(tab, to: entry.index)
                        store.select(tab)
                    }
                }
                menus.append(UIMenu(title: "Recently Closed Tabs", options: .displayInline, children: reopen))
            }
            completion(menus)
        }])
    }

    /// Long-press on the tabs button (Safari): close this / all tabs, new tab, private.
    private func tabsMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            let browser = self.browser, store = self.store
            // Close All keeps pinned tabs, so they aren't counted.
            let count = store.visibleTabs.filter { !$0.isPinned }.count
            var close: [UIMenuElement] = []
            if let tab = store.selected {
                close.append(UIAction(title: "Close This Tab", image: UIImage(systemName: "xmark")) { _ in store.close(tab) })
            }
            if count > 1 {
                close.append(UIAction(title: "Close All \(count) Tabs", image: UIImage(systemName: "xmark.square"),
                                      attributes: .destructive) { _ in
                    let isPrivate = store.isPrivate
                    store.closeAll(isPrivate: isPrivate)
                    if isPrivate { store.setPrivate(false) }
                })
            }
            let open: [UIMenuElement] = [
                UIAction(title: "New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in browser.newTab(isPrivate: false) },
                store.isPrivate
                    ? UIAction(title: "Leave Private Browsing", image: UIImage(systemName: "hand.raised.slash")) { _ in
                        store.setPrivate(false)
                        if store.visibleTabs.isEmpty { store.open(nil, isPrivate: false) }
                    }
                    : UIAction(title: "New Private Tab", image: UIImage(systemName: "hand.raised")) { _ in browser.newTab(isPrivate: true) },
            ]
            completion([UIMenu(options: .displayInline, children: open), UIMenu(options: .displayInline, children: close)])
        }])
    }

    /// The page menu (features register its sections in `PageMenu`).
    private func pageMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self, let tab = self.store.selected else { completion([]); return }
            var children = PageMenu.menu(for: tab, in: self.browser).children
            if children.isEmpty { children = self.fallbackPageMenu(tab) } else { children.append(self.settingsMenuGroup()) }
            completion(children)
        }])
    }

    /// Settings, last in the page menu (as on iPhone): the app's settings are one tap from the toolbar.
    private func settingsMenuGroup() -> UIMenu {
        let browser = self.browser
        let settings = UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { _ in Panels.showSettings(browser) }
        settings.accessibilityIdentifier = "menu.settings"
        return UIMenu(options: .displayInline, children: [settings])
    }

    /// Until features register page menu sections: zoom and the app's panels.
    private func fallbackPageMenu(_ tab: Tab) -> [UIMenuElement] {
        let browser = self.browser
        let zoom = UIMenu(options: .displayInline, children: [
            UIAction(title: "Zoom Out", image: UIImage(systemName: "textformat.size.smaller")) { _ in browser.zoom(by: -1) },
            UIAction(title: "Actual Size", image: UIImage(systemName: "textformat.size")) { _ in browser.zoom(by: 0) },
            UIAction(title: "Zoom In", image: UIImage(systemName: "textformat.size.larger")) { _ in browser.zoom(by: 1) },
        ])
        let save = UIMenu(options: .displayInline, children: [
            UIAction(title: "Add Bookmark", image: UIImage(systemName: "book")) { _ in browser.kiteAddBookmark() },
            UIAction(title: "Add to Reading List", image: UIImage(systemName: "eyeglasses")) { _ in browser.kiteAddToReadingList() },
        ])
        let app = UIMenu(options: .displayInline, children: [
            UIAction(title: "Downloads", image: UIImage(systemName: "arrow.down.circle")) { _ in Panels.showDownloads(browser) },
            UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { _ in Panels.showSettings(browser) },
        ])
        return [zoom, save, app]
    }
}
