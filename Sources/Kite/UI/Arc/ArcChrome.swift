import AppKit

extension Notification.Name {
    static let arcDownloadsChanged = Notification.Name("KiteArcDownloadsChanged")
}

/// Arc's interface: a neutral window background, the sidebar on the left or the right
/// (with the traffic lights at its top left), the web page as an inset rounded card, and
/// the command bar instead of a new-tab page.
@MainActor
final class ArcChrome: BrowserChrome, PageInkHost {
    unowned let controller: BrowserWindowController
    var model: BrowserModel { controller.model }

    let root = ArcRootView()
    /// Beside the sidebar over a collapsed tab group: "New" and the group's tabs (ArcGroupFlyout.swift).
    private(set) lazy var groupFlyout = ArcGroupFlyout(chrome: self)
    var view: NSView { root }
    private(set) var sidebar: ArcSidebarView!
    let cardShadow = ArcCardShadowView()
    let card = ArcCardView()
    private let cardBorder = ArcCardBorderView()
    let sheet = ArcPageSheet()
    private let glass = ArcSidebarGround()
    private let resizeHandle = ArcResizeHandle()
    private let edgeZone = ArcEdgeZone()
    private let overlay = ArcSidebarOverlay()
    private let windowControls = ArcWindowControls()
    /// Light or dark page in front: picks the white or the black chrome.
    private(set) var pageTone: ArcPageTone!
    /// Colorful sidebar: the ink beside the page in front.
    private(set) var pageInk: ArcPageInk!

    /// The page edge the colorful sidebar mirrors: the one beside the sidebar.
    var inkEdge: PageEdge { sidebarOnRight ? .trailing : .leading }
    var inkView: NSView { root }
    var mirrorDepth: CGFloat { sheet.zone }
    /// The sidebar takes its colors from the page it touches: in a split, the pane along the
    /// sidebar's edge (the leftmost with the sidebar on the left, the rightmost on the right, the
    /// top one of a stack), whichever pane has the focus.
    var inkTab: Tab? {
        guard let selected = model.selectedTab else { return nil }
        return controller.splitsIfLoaded?.group(for: selected)?.pane(along: inkEdge) ?? selected
    }

    private var sidebarWidth: CGFloat
    private(set) var sidebarHidden: Bool
    /// Settings ▸ Appearance ▸ Sidebar on the right: everything else mirrors around it.
    private(set) var sidebarOnRight: Bool
    private var overlayShown = false
    private var isFullScreen = false
    private var isAnimatingSidebar = false
    private(set) var palette = ArcPalette.light
    /// Colorful sidebar: the window's ground around the page card (`ArcPalette.edge`).
    private let colorLayer = CAGradientLayer()
    private var observers: [NSObjectProtocol] = []
    private var hideOverlayWork: DispatchWorkItem?
    private var appearanceApplied = false
    /// The colorful-sidebar setting as last applied (its notification is shared with other sidebar settings).
    private var monitorsColors = false
    /// Settings ▸ Sidebar color as last applied.
    private(set) var sidebarColor = Preferences.shared.arcSidebarColor
    private var websiteDarkModeEnabled = WebsiteDarkMode.enabled
    private var draggingTab: Tab?
    /// A split dragged by its sidebar row (ArcSplitDrag.swift).
    var draggingSplit: SplitGroup?
    /// A pill pulled out of its split's row: dropped in the list, the tab leaves the split.
    var paneLeavingSplit: Tab?
    /// The tab in front when the mouse went down on a row (pressing selects at once): the one a drag from that
    /// row splits with.
    var tabBeforePress: Tab?
    private weak var activePopover: NSPopover?
    /// The color the space editor shows while choosing (nil: the current space's own).
    private(set) var previewColor: SpaceColor?

    // Split view, Peek, the ⌃Tab switcher and the command bar are the shared
    // ones (UI/Shared, forwarded in ArcSplit.swift / ArcOverlays.swift).
    private var dropZone: ArcSplitDropZone?
    /// ⌘-clicked tabs, in click order.
    private(set) var multiSelection: [UUID] = []

    init(controller: BrowserWindowController) {
        self.controller = controller
        let saved = Preferences.shared.arcSidebarWidth
        sidebarWidth = saved >= ArcMetrics.minSidebarWidth
            ? min(saved, ArcMetrics.maxSidebarWidth) : ArcMetrics.defaultSidebarWidth
        sidebarHidden = Preferences.shared.arcSidebarHidden
        sidebarOnRight = Preferences.shared.arcSidebarOnRight
        root.chrome = self
        pageTone = ArcPageTone(chrome: self)
        pageInk = ArcPageInk(chrome: self)
        sidebar = ArcSidebarView(chrome: self)
        sheet.edge = inkEdge
        root.addSubview(cardShadow)
        root.addSubview(sheet)
        sheet.addSubview(card)
        root.addSubview(cardBorder)
        glass.isHidden = true
        root.addSubview(glass)
        root.addSubview(sidebar)
        resizeHandle.chrome = self
        root.addSubview(resizeHandle)
        edgeZone.onEnter = { [unowned self] in self.showOverlay() }
        root.addSubview(edgeZone)
        overlay.isHidden = true
        overlay.onExit = { [unowned self] in self.scheduleOverlayHide() }
        overlay.onEnter = { [unowned self] in self.hideOverlayWork?.cancel() }
        root.addSubview(overlay)
        ArcDownloadsHub.register()
    }

    // MARK: BrowserChrome

    func didInstall() {
        let web = controller.webContainer
        web.frame = card.bounds
        web.autoresizingMask = [.width, .height]
        card.addSubview(web)
        card.webContainer = web
        if let window = controller.window {
            isFullScreen = window.isFullScreenPresentation
            let center = NotificationCenter.default
            let names: [Notification.Name] = [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                                              NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification]
            for name in names {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated { self?.fullScreenChanged(note.name) }
                })
            }
        }
        observers.append(NotificationCenter.default.addObserver(forName: .arcDownloadsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sidebar.downloadsChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sidebar.needsLayout = true
                if self.websiteDarkModeEnabled != WebsiteDarkMode.enabled {
                    self.websiteDarkModeEnabled = WebsiteDarkMode.enabled
                    self.pageColorsChanged()
                }
            }
        })
        // Auto-archive of idle Today tabs: the controller (Interface.autoArchivesTabs).
        observers.append(NotificationCenter.default.addObserver(forName: .arcAppearanceChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyAppearanceMode() }
        })
        applyAppearanceMode()
        // Settings ▸ Tabs: sidebar width and "Hide the sidebar".
        observers.append(NotificationCenter.default.addObserver(forName: .arcSidebarSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let saved = Preferences.shared.arcSidebarWidth
                let width = saved >= ArcMetrics.minSidebarWidth ? min(saved, ArcMetrics.maxSidebarWidth) : ArcMetrics.defaultSidebarWidth
                if width != self.sidebarWidth { self.sidebarWidth = width; self.root.needsLayout = true }
                let color = Preferences.shared.arcSidebarColor
                if color != self.sidebarColor || self.pageInk.isOn != self.monitorsColors {
                    self.sidebarColor = color
                    self.monitorsColors = self.pageInk.isOn
                    self.refreshColors()
                    self.sidebar.bottomBar.updateSelection()
                }
                self.setSidebarOnRight(Preferences.shared.arcSidebarOnRight)
                self.setSidebarHidden(Preferences.shared.arcSidebarHidden, animated: self.root.window?.isVisible == true)
            }
        })

        sidebar.isFullScreen = isFullScreen && controller.browserWindow.edgeFullScreen == nil
        colorLayer.isHidden = true
        colorLayer.startPoint = CGPoint(x: 0.5, y: 0)
        colorLayer.endPoint = CGPoint(x: 0.5, y: 1)
        root.layer?.insertSublayer(colorLayer, at: 0)
        monitorsColors = pageInk.isOn
        refreshColors()
        sidebar.reloadAll()
        sidebar.downloadsChanged()
        updateCardState()
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        positionTrafficLights()
        if let window = controller.window, window.firstResponder === window { window.makeFirstResponder(root) }
        #if DEBUG
        ArcSelfTest.runIfRequested(self)
        ArcGlassSelfTest.runIfRequested(self)
        ArcDesignShot.runIfRequested(self)
        ArcDesignShot.chromeInstalled(self)
        ArcLayoutShots.runIfRequested(self)
        #endif
    }

    func willUninstall() {
        // Splits stay (the controller's); Peek, switcher and command bar ended already.
        // Popovers and sheets end now, not after an animation: their callbacks
        // (popoverDidClose, the sheet's completion) must not outlive this chrome.
        activePopover?.close()
        activePopover = nil
        if appearanceApplied { controller.window?.appearance = nil }
        hideOverlayWork?.cancel()
        pageTone.stop()
        pageInk.leave()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        card.webContainer = nil
        let web = controller.webContainer
        web.removeFromSuperview()
        web.layer?.backgroundColor = nil
        windowControls.detach()
        controller.browserWindow.trafficLightsHidden = false
        controller.browserWindow.trafficLightsX = nil
        controller.browserWindow.titlebarHeight = nil
    }

    func handle(_ event: ModelEvent) {
        switch event {
        case .structure:
            // Another layout (or a drop) may have reordered tabs: groups stay contiguous.
            model.normalizeGroups()
            pruneMultiSelection()
            pageTone.prune()
            pageInk.prune()
            sidebar.structureChanged()
            updateCardState()
            groupFlyout.refresh()
        case .selection:
            // A collapsed group shows its selected tab (Dia): selecting one never expands it.
            sidebar.selectionChanged()
            updateCardState()
            refreshColors()
        case .tab(let tab, let field):
            sidebar.tabChanged(tab, field)
            pageTone.tabChanged(tab, field)
            pageInk.tabChanged(tab, field)
            if tab === model.selectedTab, field == .url || field == .loading { updateCardState() }
        case .spaces:
            sidebar.spacesChanged()
            applyPalette()
        }
    }

    func focusAddressBar() {
        let tab = model.selectedTab
        showCommandBar(tab == nil ? .newTab : .currentTab)
    }

    func newTabRequested() { showCommandBar(.newTab) }

    func toggleSidebar() { setSidebarHidden(!sidebarHidden, animated: true) }

    /// Arc has no new-tab page: an empty tab shows the space color.
    func newTabPage(for tab: Tab) -> NSView? { nil }

    // Split view, Peek and ⌘W in a split are the controller's (shared by every preset).

    // MARK: Layout

    var cardFrame: NSRect { card.frame }

    private func targetCardFrame(hidden: Bool) -> NSRect {
        let b = root.bounds
        if hidden {
            let inset = isFullScreen ? 0 : ArcMetrics.hiddenCardInset
            return b.insetBy(dx: inset, dy: inset)
        }
        let inset = ArcMetrics.cardInset
        return NSRect(x: sidebarOnRight ? inset : sidebarWidth, y: inset, width: max(0, b.width - sidebarWidth - inset),
                      height: max(0, b.height - inset * 2))
    }

    private func dockedSidebarFrame(hidden: Bool) -> NSRect {
        let width = root.bounds.width
        let x = sidebarOnRight ? (hidden ? width + 2 : width - sidebarWidth) : (hidden ? -sidebarWidth - 2 : 0)
        return NSRect(x: x, y: 0, width: sidebarWidth, height: root.bounds.height)
    }

    /// The sidebar's edge beside the page, in root coordinates (the resize handle straddles it).
    private var sidebarInnerEdge: CGFloat { sidebarOnRight ? root.bounds.width - sidebarWidth : sidebarWidth }

    /// Moves the sidebar to the other side of the window (Settings), at once: the card, the
    /// handle, the reveal strip, the traffic lights and the colorful sidebar's mirror follow.
    func setSidebarOnRight(_ right: Bool) {
        guard right != sidebarOnRight else { return }
        if overlayShown {
            overlayShown = false
            hideOverlayWork?.cancel()
            returnSidebarToRoot()
        }
        sidebarOnRight = right
        sheet.edge = inkEdge
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        positionTrafficLights()
        pageColorsChanged()   // the colorful sidebar reads the other edge of the page now
    }

    fileprivate func layoutRoot() {
        let b = root.bounds
        guard !isAnimatingSidebar else { return }
        CATransaction.arcWithoutAnimation { colorLayer.frame = b }
        let cardRect = targetCardFrame(hidden: sidebarHidden)
        sheet.frame = b
        card.frame = cardRect
        cardShadow.frame = cardRect
        cardBorder.frame = cardRect
        card.cornerRadius = sidebarHidden && isFullScreen ? 0 : ArcMetrics.cardRadius
        cardShadow.cornerRadius = card.cornerRadius
        cardBorder.cornerRadius = card.cornerRadius
        if !overlayShown { sidebar.frame = dockedSidebarFrame(hidden: sidebarHidden) }
        // 9 pt wide, 6 of them over the margin beside the card.
        resizeHandle.frame = NSRect(x: sidebarOnRight ? sidebarInnerEdge - 3 : sidebarInnerEdge - 6, y: 0, width: 9, height: b.height)
        resizeHandle.isHidden = sidebarHidden
        edgeZone.frame = NSRect(x: sidebarOnRight ? b.width - 8 : 0, y: 0, width: 8, height: b.height)
        edgeZone.isHidden = !sidebarHidden
        if overlayShown { overlay.frame = overlayFrame() }
        dropZone?.frame = cardRect
        updateGlass()
        // On the right, the traffic lights follow the sidebar as the window's width changes.
        if sidebarOnRight, lightsX != dockedSidebarFrame(hidden: false).minX { positionTrafficLights() }
    }

    func updateCardState() {
        let tab = model.selectedTab
        let hasPage = tab != nil && !(tab?.isNewTabPage ?? true)
        let split = visibleSplit != nil
        card.hasPage = hasPage
        card.isSplit = split
        cardShadow.isHidden = split
        cardBorder.hasPage = hasPage
        cardBorder.isSplit = split
        updateGlass()
    }

    /// Puts the glass where the sidebar is, over the mirrored page or (revealed) the page itself.
    func updateGlass() {
        let shown = palette.glass != nil && card.hasPage && !card.isSplit && !PageFullscreen.shared.isActive
        sheet.set(card: card.frame, mirrors: shown && !sidebarHidden && !isAnimatingSidebar)
        glass.isHidden = !shown || (sidebarHidden && !overlayShown) || isAnimatingSidebar
        CATransaction.arcWithoutAnimation {
            glass.show(overlayShown ? overlay.frame : sidebar.frame, radius: overlayShown ? 10 : 0, fromLeftEdge: sidebarOnRight)
        }
        // Revealed, the sidebar lies over the whole page, not beside its edge: one ink.
        if let read = palette.glass { glass.set(!sidebarHidden ? read.map : read.isDark ? .dark : .light) }
        overlay.layer?.backgroundColor = shown ? nil : palette.background.cgColor
        CATransaction.arcWithoutAnimation {
            colorLayer.isHidden = palette.edge.isEmpty
            guard !palette.edge.isEmpty, root.bounds.height > 0 else { return }
            let top = card.frame.minY, step = card.frame.height / CGFloat(palette.edge.count), height = root.bounds.height
            colorLayer.locations = palette.edge.indices.map { NSNumber(value: Double((top + (CGFloat($0) + 0.5) * step) / height)) }
            colorLayer.colors = palette.edge.map(\.cgColor)
        }
    }

    // MARK: Colors

    /// Re-reads what the chrome's color comes from and applies it, in the same transaction as
    /// the page it belongs to.
    func refreshColors() {
        pageTone.update()
        pageInk.update()
        applyPalette()
    }

    /// The color mode or "Force dark mode" changed: pages may take other colors.
    private func pageColorsChanged() {
        pageTone.appearanceChanged()
        pageInk.appearanceChanged()
        refreshColors()
    }

    func applyPalette() {
        let palette: ArcPalette
        if model.isPrivate {
            palette = .incognito
        } else if pageInk.isActive, !pageInk.rows.isEmpty, previewColor == nil {
            palette = .colorful(pageInk.blurredRows, pageInk.read)
        } else if pageTone.darkWebsite {
            palette = .darkWebsite.colored(spaceColor)
        } else {
            palette = .make(dark: pageTone.isDark ?? root.effectiveAppearance.arcIsDark).colored(spaceColor)
        }
        self.palette = palette
        CATransaction.arcWithoutAnimation { root.layer?.backgroundColor = palette.background.cgColor }
        updateGlass()
        let appearance = palette.appearance(dark: palette.isDark)
        for view in [sidebar, overlay, cardShadow, windowControls] as [NSView?] where view?.appearance?.name != appearance?.name {
            view?.appearance = appearance
        }
        sidebar.updateLocalAppearance(fades: pageInk.isFollowing)
        sidebar.accent = palette.accent
        sidebar.setTitleInk(palette.titleInk)
        // The page runs into the colorful sidebar: no outline, no shadow between them.
        cardBorder.borderTint = palette.isDark && palette.glass == nil
        cardShadow.isFlat = palette.glass != nil
        controller.splitsIfLoaded?.view.applyStyle()   // pane focus ring in the accent
    }

    fileprivate func appearanceChanged() { pageColorsChanged() }

    /// The color the chrome takes from the space in front (or the one being chosen).
    /// Gray (no tint) unless Sidebar color is Space colors; a color being chosen always shows.
    var spaceColor: SpaceColor {
        if model.isPrivate { return .gray }
        return previewColor ?? (sidebarColor == .space ? model.currentSpace.color : .gray)
    }

    /// The user picked a space's color: the sidebar shows space colors from now on (with Page colors or Black and
    /// white the pick changed nothing anyone could see).
    func showSpaceColors() {
        guard !model.isPrivate, Preferences.shared.arcSidebarColor != .space else { return }
        Preferences.shared.arcSidebarColor = .space
        NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
    }

    /// The space editor shows `color` on the window while it is being chosen (nil: done).
    func previewSpaceColor(_ color: SpaceColor?) {
        guard color != previewColor else { return }
        previewColor = color
        applyPalette()
        sidebar.bottomBar.updateSelection()
    }

    /// Arc's per-app Light / Dark / Auto (`ArcAppearanceMode`). Applied to Arc windows only.
    func applyAppearanceMode() {
        guard let window = controller.window else { return }
        switch ArcAppearanceMode.current {
        case .light: window.appearance = NSAppearance(named: .aqua); appearanceApplied = true
        case .dark: window.appearance = NSAppearance(named: .darkAqua); appearanceApplied = true
        case .auto:
            if appearanceApplied { window.appearance = nil }
            appearanceApplied = false
        }
    }

    var sidebarDisplayedSpaceID: UUID? { sidebar?.displayedSpaceID }

    // MARK: Sidebar hide / reveal / resize

    func setSidebarHidden(_ hidden: Bool, animated: Bool) {
        guard hidden != sidebarHidden else { return }
        if sidebar.superview === overlay {
            // Also handle docking while the overlay is sliding away.
            overlayShown = false
            hideOverlayWork?.cancel()
            returnSidebarToRoot()
            let docked = dockedSidebarFrame(hidden: false)
            sidebar.frame = hidden ? dockedSidebarFrame(hidden: true) : overlay.frame.offsetBy(dx: docked.minX - overlay.frame.minX, dy: 0)
        }
        sidebarHidden = hidden
        Preferences.shared.arcSidebarHidden = hidden
        positionTrafficLights()
        guard animated, root.window != nil else { root.needsLayout = true; return }
        isAnimatingSidebar = true
        updateGlass()
        resizeHandle.isHidden = true
        edgeZone.isHidden = !hidden
        let cardRect = targetCardFrame(hidden: hidden)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = ArcMetrics.animation
            context.timingFunction = ArcMetrics.sidebarCurve
            context.allowsImplicitAnimation = true
            sidebar.animator().frame = dockedSidebarFrame(hidden: hidden)
            card.animator().frame = cardRect
            cardShadow.animator().frame = cardRect
            cardBorder.animator().frame = cardRect
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAnimatingSidebar = false
                self.root.needsLayout = true
                self.positionTrafficLights()
            }
        })
    }

    /// `x`: the pointer in root coordinates.
    func resizeSidebar(to x: CGFloat) {
        let x = sidebarOnRight ? root.bounds.width - x : x
        if x < ArcMetrics.collapseWidth {
            resizeHandle.endTracking()
            setSidebarHidden(true, animated: true)
            return
        }
        let width = round(min(max(x, ArcMetrics.minSidebarWidth), min(ArcMetrics.maxSidebarWidth, root.bounds.width - 300)))
        guard width != sidebarWidth else { return }
        sidebarWidth = width
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
    }

    func endResize() { Preferences.shared.arcSidebarWidth = sidebarWidth }

    func resetSidebarWidth() {
        sidebarWidth = ArcMetrics.defaultSidebarWidth
        Preferences.shared.arcSidebarWidth = sidebarWidth
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.allowsImplicitAnimation = true
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
        }
    }

    private func overlayFrame() -> NSRect {
        let inset: CGFloat = 6
        let x = sidebarOnRight ? root.bounds.width - inset - sidebarWidth : inset
        return NSRect(x: x, y: inset, width: sidebarWidth, height: max(0, root.bounds.height - inset * 2))
    }

    /// Where the floating sidebar slides in from and back to: past the window's edge on its side.
    private func overlayOffscreen(_ frame: NSRect) -> NSRect {
        frame.offsetBy(dx: sidebarOnRight ? root.bounds.width - frame.minX + 12 : -(frame.maxX + 12), dy: 0)
    }

    func showOverlay() {
        guard sidebarHidden, !overlayShown, root.bounds.width > 0, !isAnimatingSidebar else { return }
        hideOverlayWork?.cancel()
        overlayShown = true
        let frame = overlayFrame()
        sidebar.removeFromSuperview()
        overlay.addSubview(sidebar)
        overlay.frame = overlayOffscreen(frame)
        sidebar.frame = NSRect(origin: .zero, size: frame.size)
        sidebar.autoresizingMask = [.height]
        overlay.isHidden = false
        updateGlass()
        NSAnimationContext.runAnimationGroup({ context in
            // A light spring: slides in, settles a few points past, comes back.
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.12, 0.5, 1)
            overlay.animator().frame = frame
            glass.slide(to: frame, fromLeftEdge: sidebarOnRight, duration: context.duration, curve: context.timingFunction!)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.positionTrafficLights() }
        })
    }

    private func scheduleOverlayHide() {
        guard overlayShown else { return }
        hideOverlayWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.overlayHideCheck() }
        }
        hideOverlayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func overlayHideCheck() {
        guard overlayShown, let window = root.window else { return }
        let point = root.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        // Stay while the pointer is near (20 pt hysteresis) or something is open on it.
        if overlay.frame.insetBy(dx: -20, dy: -20).contains(point) || isCommandBarOpen || draggingTab != nil || draggingSplit != nil
            || activePopover?.isShown == true {
            scheduleOverlayHide()
            return
        }
        hideOverlay()
    }

    private func returnSidebarToRoot() {
        overlay.isHidden = true
        sidebar.removeFromSuperview()
        sidebar.autoresizingMask = []
        root.addSubview(sidebar, positioned: .above, relativeTo: glass)
    }

    private func hideOverlay() {
        guard overlayShown else { return }
        overlayShown = false
        positionTrafficLights()
        let frame = overlay.frame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let target = self.overlayOffscreen(frame)
            overlay.animator().frame = target
            self.glass.slide(to: target, fromLeftEdge: self.sidebarOnRight, duration: context.duration, curve: context.timingFunction!)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.overlayShown, self.sidebarHidden else { return }
                self.returnSidebarToRoot()
                self.sidebar.frame = self.dockedSidebarFrame(hidden: true)
                self.updateGlass()
            }
        })
    }

    /// The docked sidebar's x the traffic lights were last placed for.
    private var lightsX: CGFloat = 0

    private func positionTrafficLights() {
        let window = controller.browserWindow
        lightsX = dockedSidebarFrame(hidden: false).minX
        let visible = !sidebarHidden || overlayShown
        // At the sidebar's top left, wherever the sidebar is.
        let offset = overlayShown ? overlayFrame().origin : NSPoint(x: dockedSidebarFrame(hidden: false).minX, y: 0)
        let closeWidth = window.standardWindowButton(.closeButton)?.frame.width ?? 0
        let buttonWidth: CGFloat = closeWidth > 0 ? closeWidth : 14
        let pitch: CGFloat
        if #available(macOS 26, *) { pitch = 23 } else { pitch = 20 }
        // Let AppKit's theme frame own both titlebar height and horizontal button origins,
        // so re-tiling on title changes, activation, or hovering the green zoom button never
        // snaps the traffic lights back to AppKit's default top-left corner.
        window.trafficLightsX = (offset.x + ArcMetrics.trafficLightX - buttonWidth / 2, pitch)
        window.titlebarHeight = (offset.y + ArcMetrics.navCenterY) * 2
        window.trafficLightsHidden = !visible
        window.edgeFullScreen?.placeButtons(in: sidebar, centerY: ArcMetrics.navCenterY)
        if visible && !isFullScreen && !window.styleMask.contains(.fullScreen) {
            windowControls.attach(to: window, in: sidebar)
        } else {
            windowControls.detach()
        }
    }

    func fullScreenChanged(_ name: Notification.Name) {
        switch name {
        case NSWindow.willEnterFullScreenNotification: isFullScreen = true
        case NSWindow.willExitFullScreenNotification: isFullScreen = false
        default: break
        }
        sidebar.isFullScreen = isFullScreen && controller.browserWindow.edgeFullScreen == nil
        root.needsLayout = true
        positionTrafficLights()
    }

    // MARK: Command bar (shared; see ArcOverlays.swift)

    /// The sidebar is docked or slid in over the page.
    var isSidebarOnScreen: Bool { !sidebarHidden || overlayShown }

    /// The command bar closed: the hover overlay may slide away again.
    func overlayMayHide() { if overlayShown { scheduleOverlayHide() } }

    // MARK: Actions

    func select(_ tab: Tab) {
        clearMultiSelection()
        model.select(tab)
        if let webView = tab.webView, webView.window != nil { root.window?.makeFirstResponder(webView) }
    }

    func close(_ tab: Tab) { closeTabKeepingSplit(tab) }

    // MARK: Multi-selection (⌘-click)

    func toggleMultiSelect(_ tab: Tab) {
        if multiSelection.isEmpty, let current = model.selectedTab, current !== tab { multiSelection = [current.id] }
        if let index = multiSelection.firstIndex(of: tab.id) { multiSelection.remove(at: index) } else { multiSelection.append(tab.id) }
        if multiSelection.count == 1, multiSelection.first == model.selectedTab?.id { multiSelection = [] }
        sidebar.currentSpace?.updateSelection()
    }

    func clearMultiSelection() {
        guard !multiSelection.isEmpty else { return }
        multiSelection = []
        sidebar.currentSpace?.updateSelection()
    }

    func multiSelectedTabs() -> [Tab] { multiSelection.compactMap { model.tab(id: $0) } }

    private func pruneMultiSelection() {
        let before = multiSelection.count
        multiSelection.removeAll { model.tab(id: $0) == nil }
        if multiSelection.count != before { sidebar.currentSpace?.updateSelection() }
    }

    func clearToday() {
        model.clearTodayTabs()
    }

    func copyURL() {
        guard let url = model.selectedTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        sidebar.showToast("Copied URL")
    }

    func dragBegan(_ tab: Tab) {
        draggingTab = tab
        sidebar.setDragHidden(tab)
        // Dropping on the page splits it with the current tab (or adds it to the split on screen). The dragged tab is
        // the current one itself once it was pressed: over the page the tab in front before comes back.
        var beneath: Tab?
        if tab === model.selectedTab, visibleSplit == nil { beneath = splitPartner(for: tab) }
        if let current = model.selectedTab, current !== tab || visibleSplit != nil || beneath != nil, peek == nil {
            let zone = ArcSplitDropZone(chrome: self, dragged: tab, beneath: beneath)
            zone.frame = card.frame
            root.addSubview(zone, positioned: .above, relativeTo: sheet)
            dropZone = zone
        }
    }

    /// The tab a drop of `tab` (the current one) on the page opens beside: the one in front before it was pressed,
    /// else the one used last in this space.
    private func splitPartner(for tab: Tab) -> Tab? {
        let space = model.currentSpace
        if let before = tabBeforePress, before !== tab, model.contains(before), model.space(of: before) === space,
           controller.splits.canShow(tab, with: before) { return before }
        return model.recentlyUsedTab(in: space.tabs + space.pinned, excluding: tab).flatMap { controller.splits.canShow(tab, with: $0) ? $0 : nil }
    }

    func dragEnded() {
        dropZone?.dragEnded()
        tabBeforePress = nil
        draggingTab = nil
        draggingSplit = nil
        paneLeavingSplit = nil
        dropZone?.removeFromSuperview()
        dropZone = nil
        sidebar.setDragHidden(nil)
        if overlayShown { scheduleOverlayHide() }
    }

    /// The content drop zone while a sidebar drag is in progress (tests).
    var activeDropZone: ArcSplitDropZone? { dropZone }

    /// Applies a sidebar drop of a tab. Returns false if it does not apply.
    @discardableResult
    func move(_ tab: Tab, to target: ArcDropTarget) -> Bool {
        switch target {
        case .favorites(let index):
            if tab.kind != .favorite, model.favorites.count >= ArcMetrics.maxFavorites { return false }
            model.move(tab, to: .favorites, index: index)
        case .pinned(let index):
            model.arcMoveToPinned(tab, index: index)
        case .folder(let id, let index):
            guard let folder = model.currentSpace.folder(id: id) else { return false }
            model.arcMove(tab, toFolder: folder, index: index)
        case .today(let index):
            model.arcMoveToToday(tab, index: index)
        case .group(let id, let index):
            guard let group = model.group(id: id), model.liveGroups.contains(where: { $0 === group }) else { return false }
            model.arcMove(tab, toGroup: group, index: index)
        case .tab(let id):
            guard let other = model.tab(id: id), canSplit(tab, onto: other) else { return false }
            controller.splits.show(tab, with: other)
        }
        return true
    }

    func openDropped(_ url: URL, at target: ArcDropTarget) {
        let tab = model.newTab(url: url)
        if target != .today(0) { move(tab, to: target) }
    }

    /// Drop on a space icon in the bottom bar: the tab moves to that space.
    @discardableResult
    func moveTab(_ tab: Tab, toSpaceAt index: Int) -> Bool {
        guard model.spaces.indices.contains(index), model.space(of: tab) !== model.spaces[index] || tab.kind != .normal
        else { return false }
        model.move(tab, toSpaceAt: index)
        sidebar.showToast("Moved to \(model.spaces[index].name)")
        return true
    }

    // MARK: Menus

    // contextMenu(for:) and the group menu: ArcMenus.swift (Ardia's menus).

    func spaceMenu(for space: Space) -> NSMenu {
        let menu = NSMenu()
        guard let index = model.spaces.firstIndex(where: { $0 === space }) else { return menu }
        menu.addItem(ArcMenuItem("Rename Space") { [weak self] in
            guard let self else { return }
            if self.model.currentSpace !== space { self.model.selectSpace(at: index) }
            self.sidebar.spaceView(for: space).beginRename()
        })
        menu.addItem(ArcMenuItem("Edit Space…") { [weak self] in self?.showSpaceEditor(for: space) })
        if !model.isPrivate {
            let colors = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let dark = root.effectiveAppearance.arcIsDark
            for color in SpaceColor.allCases {
                let item = ArcMenuItem(color.title) { [weak self] in
                    guard let self else { return }
                    if space.color != color {
                        space.color = color
                        self.model.updateSpace(space)
                    }
                    self.showSpaceColors()
                }
                item.image = color.swatch(dark: dark)
                item.state = space.color == color ? .on : .off
                sub.addItem(item)
            }
            colors.submenu = sub
            menu.addItem(colors)
        }
        menu.addItem(.separator())
        let left = ArcMenuItem("Move Left") { [weak self] in self?.model.moveSpace(from: index, to: index - 1) }
        left.isEnabled = index > 0
        menu.addItem(left)
        let right = ArcMenuItem("Move Right") { [weak self] in self?.model.moveSpace(from: index, to: index + 1) }
        right.isEnabled = index < model.spaces.count - 1
        menu.addItem(right)
        menu.addItem(.separator())
        let delete = ArcMenuItem("Delete Space") { [weak self] in self?.deleteSpace(space) }
        delete.isEnabled = model.spaces.count > 1
        menu.addItem(delete)
        return menu
    }

    /// Deletes a space at once (no sheet): its tabs close, and the toast's Undo (or ⌘Z) brings it all back.
    func deleteSpace(_ space: Space) {
        guard let index = model.spaces.firstIndex(where: { $0 === space }) else { return }
        let name = space.name
        model.removeSpace(at: index)
        sidebar.showToast("Deleted \u{201C}\(name)\u{201D}", action: ("Undo", { [weak self] in
            guard let self else { return }
            self.model.undo.settle()
            if UndoCenter.shared.undoTitle(in: self.model) == "Undo Delete Space" { UndoCenter.shared.undo(in: self.model) }
        }))
    }

    /// A space's icon in its color, for menus (a dot when it has no symbol).
    static func menuImage(for space: Space) -> NSImage? {
        let ink = space.color.ink(dark: NSApp.effectiveAppearance.arcIsDark)
        let name = space.icon.isEmpty ? "circle.fill" : space.icon
        if name != "circle.fill", let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold).applying(.init(paletteColors: [ink]))) {
            return symbol
        }
        return space.color.swatch(diameter: 8, dark: NSApp.effectiveAppearance.arcIsDark)
    }

    func showSpaceEditor(for space: Space?) {
        activePopover?.performClose(nil)
        let editor = ArcSpaceEditor(chrome: self, space: space)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = editor
        popover.contentViewController = editor
        editor.popover = popover
        activePopover = popover
        if sidebarHidden && !overlayShown {   // the bar is off the window: beside the edge it slides in from
            let edge = NSRect(x: sidebarOnRight ? root.bounds.width - 1 : 0, y: root.bounds.height - 24, width: 1, height: 1)
            popover.show(relativeTo: edge, of: root, preferredEdge: sidebarOnRight ? .minX : .maxX)
        } else if let space, let icon = sidebar.bottomBar.button(for: space) {
            popover.show(relativeTo: icon.bounds, of: icon, preferredEdge: .minY)
        } else {
            let anchor = sidebar.bottomBar.plusButton
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: sidebarOnRight ? .minX : .maxX)
        }
    }

    func plusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ArcMenuItem("New Tab", key: "t") { [weak self] in self?.showCommandBar(.newTab) })
        menu.addItem(ArcMenuItem("New Folder") { [weak self] in self?.newFolder(with: []) })
        let split = ArcMenuItem("New Split View", key: "=", modifiers: [.control, .shift]) { [weak self] in
            self?.addSplitRequested()
        }
        split.isEnabled = model.selectedTab != nil && (visibleSplit?.count ?? 0) < SplitManager.maxPanes
        menu.addItem(split)
        menu.addItem(.separator())
        menu.addItem(ArcMenuItem("New Space…") { [weak self] in self?.showSpaceEditor(for: nil) })
        return menu
    }

    /// Creates a folder at the end of Pinned (with `tabs` in it) and starts renaming it.
    func newFolder(with tabs: [Tab]) {
        if ArcSpaceView.collapsedState(model.currentSpace) { sidebar.currentSpace?.setPinnedCollapsed(false) }
        let folder = model.arcNewFolder(with: tabs)
        DispatchQueue.main.async { [weak self] in
            guard let self, let row = self.sidebar.currentSpace?.folderRow(for: folder) else { return }
            self.sidebar.currentSpace?.scrollToVisible(row)
            row.beginRename()
        }
    }

    func folderMenu(for folder: PinnedFolder) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ArcMenuItem("Rename Folder") { [weak self] in
            self?.sidebar.currentSpace?.folderRow(for: folder)?.beginRename()
        })
        menu.addItem(ArcMenuItem(folder.isCollapsed ? "Expand Folder" : "Collapse Folder") { [weak self] in
            self?.model.arcSetCollapsed(folder, !folder.isCollapsed)
        })
        menu.addItem(ArcMenuItem("New Folder") { [weak self] in self?.newFolder(with: []) })
        menu.addItem(.separator())
        menu.addItem(ArcMenuItem("Ungroup (Keep Tabs)") { [weak self] in self?.model.arcUngroup(folder) })
        let count = model.currentSpace.children(of: folder).count
        let delete = ArcMenuItem(count > 0 ? "Delete Folder and \(count) Tab\(count == 1 ? "" : "s")" : "Delete Folder") {
            [weak self] in self?.model.arcDeleteFolder(folder)
        }
        menu.addItem(delete)
        return menu
    }

    func downloadsMenu() -> NSMenu {
        let menu = NSMenu()
        let header = NSMenuItem(title: "Downloads", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let items = DownloadManager.shared.items(visibleIn: model)
        if items.isEmpty {
            let none = NSMenuItem(title: "No Downloads", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for item in items.prefix(10) {
            var title = item.filename.isEmpty ? "Downloading…" : item.filename
            if item.failed { title += " — Failed" } else if !item.finished {
                title += " — \(DownloadText.status(item))"
            }
            let entry = ArcMenuItem(title) { DownloadManager.shared.reveal(item) }
            if let path = item.destination?.path, item.finished {
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 16, height: 16)
                entry.image = icon
            }
            menu.addItem(entry)
        }
        menu.addItem(ArcMenuItem("Open Downloads Folder") {
            NSWorkspace.shared.open(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
        })
        if items.contains(where: { $0.finished || $0.failed }) {
            menu.addItem(ArcMenuItem("Clear Finished Downloads") { DownloadManager.shared.clearFinished() })
        }
        menu.addItem(.separator())
        menu.addItem(ArcMenuItem("Show All Downloads", key: "l", modifiers: [.command, .option]) { [weak self] in
            self?.controller.showDownloadsPage(nil)
        })
        return menu
    }

    func siteControlsMenu() -> NSMenu {
        let menu = NSMenu()
        guard let tab = model.selectedTab else { return menu }
        let displayURL = tab.displayURL
        let host = NSMenuItem(title: displayURL?.arcDisplayHost ?? "", action: nil, keyEquivalent: "")
        host.isEnabled = false
        menu.addItem(host)
        let (secTitle, secSymbol): (String, String) = switch tab.security {
        case .secure: ("Connection is secure", "lock.fill")
        case .mixedContent: ("Connection is partially secure", "exclamationmark.triangle.fill")
        case .insecure: ("Connection is not secure", "lock.open.fill")
        case .internalPage: ("Kite page", "sparkles")
        case .file: ("Local file", "doc")
        case .none: ("Connection is not secure", "lock.open.fill")
        }
        let security = NSMenuItem(title: secTitle, action: nil, keyEquivalent: "")
        security.isEnabled = false
        security.image = ArcImages.symbol(secSymbol, size: 12)
        menu.addItem(security)
        if let title = SiteBlocking.menuTitle(for: tab) {
            menu.addItem(ArcMenuItem(title) { [weak tab] in if let tab { SiteBlocking.toggle(for: tab) } })
        }
        menu.addItem(.separator())
        let zoom = Int(round((tab.webView?.pageZoom ?? 1) * 100))
        let zoomItem = NSMenuItem(title: "Zoom: \(zoom)%", action: nil, keyEquivalent: "")
        zoomItem.isEnabled = false
        menu.addItem(zoomItem)
        menu.addItem(ArcMenuItem("Zoom In") { [weak self] in self?.controller.zoomIn(nil) })
        menu.addItem(ArcMenuItem("Zoom Out") { [weak self] in self?.controller.zoomOut(nil) })
        menu.addItem(ArcMenuItem("Actual Size") { [weak self] in self?.controller.actualSize(nil) })
        menu.addItem(.separator())
        menu.addItem(ArcMenuItem("Copy URL") { [weak self] in self?.copyURL() })
        if let url = displayURL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            menu.addItem(ArcMenuItem("Open in Default Browser") { NSWorkspace.shared.open(url) })
        }
        return menu
    }
}

/// Menu item running a closure.
final class ArcMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command], handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        MainActor.assumeIsolated { Shortcuts.remapHint(self) }   // the key that command has now (Settings ▸ Keyboard shortcuts)
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

/// Relays DownloadManager changes to every Arc window (registered once).
@MainActor
enum ArcDownloadsHub {
    private static var registered = false
    static func register() {
        guard !registered else { return }
        registered = true
        DownloadManager.shared.onChange.append {
            NotificationCenter.default.post(name: .arcDownloadsChanged, object: nil)
        }
    }
}

// MARK: - Row highlights

/// What the highlight of every sidebar row depends on, looked up once per pass over
/// the rows: `visibleSplit` and `selectedTab` each search the window's tabs.
@MainActor
struct ArcRowHighlights {
    private let multiSelected: Set<UUID>
    private let split: SplitGroup?
    private let selected: Tab?

    init(_ chrome: ArcChrome) {
        multiSelected = Set(chrome.multiSelection)
        split = chrome.visibleSplit
        selected = split == nil ? nil : chrome.model.selectedTab
    }

    /// How a sidebar row is highlighted besides hover/press/current.
    func state(of tab: Tab) -> ArcRowState {
        if multiSelected.contains(tab.id) { return .multiSelected }
        if let split, split.tabs.contains(tab), tab !== selected { return .visible }
        return .normal
    }
}

// MARK: - Root and card views

final class ArcRootView: ArcFlippedView {
    weak var chrome: ArcChrome?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Takes focus when no page can (empty window), so key equivalents and
    /// menu validation still reach the window controller. Never from a click on the
    /// chrome around the page: the focus stays in the page.
    override var acceptsFirstResponder: Bool { !KeyboardFocus.isMouseDown }

    override func layout() {
        super.layout()
        chrome?.layoutRoot()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        chrome?.appearanceChanged()
    }
}

/// The rounded "card" holding the web content: clips it to the corner radius.
/// Kept free of borders because `ArcPageSheet` replicates it into the sidebar mirror.
/// With no page in it (a window without tabs, an empty tab) it shows the new tab picture, the
/// same one the Horizontal layout's new tab page shows (`Wallpaper`: Kite's valley or the user's).
final class ArcCardView: ArcFlippedView {
    weak var webContainer: NSView?
    var hasPage = false { didSet { if hasPage != oldValue { needsDisplay = true; updatePicture() } } }
    var cornerRadius: CGFloat = ArcMetrics.cardRadius { didSet { if cornerRadius != oldValue { needsDisplay = true } } }
    /// Split view: the panes draw their own cards over the chrome.
    var isSplit = false { didSet { if isSplit != oldValue { needsDisplay = true; updatePicture() } } }
    private let picture = CALayer()
    /// Counted in `Wallpaper.pageAppeared` while on screen.
    private(set) var showsPicture = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        picture.contentsGravity = .resizeAspectFill
        picture.masksToBounds = true
        picture.isHidden = true
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.insertSublayer(picture, at: 0)
        NotificationCenter.default.addObserver(self, selector: #selector(pictureChanged), name: Wallpaper.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        let dark = effectiveAppearance.arcIsDark
        // No page: the picture, on its night sky until it is decoded.
        layer.backgroundColor = isSplit ? NSColor.clear.cgColor
            : hasPage ? (dark ? NSColor(arcHex: 0x212222) : .white).cgColor : Wallpaper.nightSky.color.cgColor
        layer.borderWidth = 0
    }

    override func layout() {
        super.layout()
        for view in subviews { view.frame = bounds }
        CATransaction.arcWithoutAnimation { picture.frame = bounds }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePicture()
    }

    /// Shows the picture while the card has no page, and lets go of it (it may be purged) otherwise.
    private func updatePicture() {
        let show = !hasPage && !isSplit && window != nil
        guard show != showsPicture else { return }
        showsPicture = show
        picture.isHidden = !show
        if show {
            Wallpaper.pageAppeared()
            loadPicture()
        } else {
            Wallpaper.pageLeft()
            picture.contents = nil
        }
    }

    private func loadPicture() {
        Wallpaper.load { [weak self] in
            guard let self, self.showsPicture, let shown = Wallpaper.picture, self.picture.contents as AnyObject? !== shown.contents else { return }
            self.picture.contents = shown.contents
            guard !Motion.reduceMotion else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = 0.2
            self.picture.add(fade, forKey: "fade")
        }
    }

    /// Another picture was chosen in Settings.
    @objc private func pictureChanged() {
        picture.contents = nil
        if showsPicture { loadPicture() }
    }
}

/// Non-replicated hairline overlay around `ArcCardView` in dark mode so mirroring
/// `card` never stretches a border stripe across the sidebar.
final class ArcCardBorderView: NSView {
    var hasPage = false { didSet { if hasPage != oldValue { needsDisplay = true } } }
    var borderTint = false { didSet { if borderTint != oldValue { needsDisplay = true } } }
    var cornerRadius: CGFloat = ArcMetrics.cardRadius { didSet { if cornerRadius != oldValue { needsDisplay = true } } }
    var isSplit = false { didSet { if isSplit != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = nil
        layer.borderWidth = cornerRadius > 0 && !isSplit && borderTint && hasPage ? 0.5 : 0
        layer.borderColor = NSColor(white: 1, alpha: 0.08).cgColor
    }
}

/// Soft shadow under the card (separate view: the card clips its own shadow).
final class ArcCardShadowView: NSView {
    var cornerRadius: CGFloat = ArcMetrics.cardRadius { didSet { needsLayout = true } }
    var isFlat = false { didSet { if isFlat != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        // Fitted to Arc's light-mode falloff around the card (≈11% next to the
        // edge, gone after ~5 pt, stronger below). Dark mode: none (`Shadow` = clear).
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = isFlat || effectiveAppearance.arcIsDark ? 0 : 0.25
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)   // flipped layer: down
    }

    override func layout() {
        super.layout()
        updateShadowPath(bounds.size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateShadowPath(newSize)
    }

    /// The shadow's shape, with the card's own area cut out of it: the card is
    /// translucent with no page, and the shadow must only show around it.
    private let cutout = CAShapeLayer()

    private func updateShadowPath(_ size: NSSize) {
        guard let layer else { return }
        let rect = NSRect(origin: .zero, size: size)
        let card = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        CATransaction.arcWithoutAnimation {
            layer.shadowPath = card
            let path = CGMutablePath()
            path.addRect(rect.insetBy(dx: -24, dy: -24))
            path.addPath(card)
            cutout.fillRule = .evenOdd
            cutout.path = path
            cutout.frame = rect
            if layer.mask !== cutout { layer.mask = cutout }
        }
    }
}

/// The draggable sidebar edge (double-click resets the width).
final class ArcResizeHandle: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    weak var chrome: ArcChrome?
    private var tracking = false

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { chrome?.resetSidebarWidth(); tracking = false; return }
        tracking = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking, let root = superview else { return }
        chrome?.resizeSidebar(to: root.convert(event.locationInWindow, from: nil).x)
        window?.invalidateCursorRects(for: self)
    }

    override func mouseUp(with event: NSEvent) {
        if tracking { chrome?.endResize() }
        tracking = false
    }

    func endTracking() { tracking = false }
}

/// Invisible strip on the window edge the sidebar hides behind: hovering it reveals the
/// hidden sidebar as an overlay. Never takes clicks.
final class ArcEdgeZone: NSView {
    var onEnter: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
}

/// The floating panel the hidden sidebar slides in on: the chrome color (set by
/// `ArcChrome.applyPalette`), rounded, with a shadow.
final class ArcSidebarOverlay: ArcFlippedView {
    var onExit: (() -> Void)?
    var onEnter: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = effectiveAppearance.arcIsDark ? 0.5 : 0.22
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}
