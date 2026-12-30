import AppKit
import WebKit

/// Arc's sidebar: nav row (traffic lights live here), address pill, favorites
/// grid, the per-space pager and the bottom bar. It has no background of its
/// own; the window's neutral background shows through.
final class ArcSidebarView: ArcFlippedView {
    unowned let chrome: ArcChrome
    private var model: BrowserModel { chrome.model }

    let toggleButton = ArcIconButton(symbol: "sidebar.left", size: 16)
    /// ☰: Brave's app menu (Panels/AppMenu.swift), next to the sidebar toggle.
    let menuButton = ArcMenuButton()
    let videoDownload = ArcIconButton(symbol: "arrow.down.to.line", size: 15)
    let searchTabs = ArcIconButton(symbol: "magnifyingglass", size: 15)
    let backButton = ArcIconButton(symbol: "arrow.left", size: 16.5)
    let forwardButton = ArcIconButton(symbol: "arrow.right", size: 16.5)
    let reloadButton = ArcIconButton(symbol: "arrow.clockwise", size: 16)
    let pill: ArcAddressPill
    private let favoritesView = ArcFlippedView()
    private var tiles: [ObjectIdentifier: ArcFavoriteTile] = [:]
    private let pager = ArcFlippedView()
    let bottomBar: ArcBottomBar
    let downloadCard: ArcDownloadCard
    private let toast = ArcToast()

    private var spaceViews: [UUID: ArcSpaceView] = [:]
    private(set) var displayedSpaceID: UUID?
    private var currentSpaceView: ArcSpaceView?
    private var transitionViews: [ArcSpaceView] = []

    var isFullScreen = false { didSet { needsLayout = true } }
    var accent: NSColor = .clear { didSet { tiles.values.forEach { $0.accent = accent } } }
    private(set) var titleInk: NSColor?

    /// Ink of the tab and folder titles (private windows; nil: the neutral tokens).
    func setTitleInk(_ ink: NSColor?) {
        guard ink != titleInk else { return }
        titleInk = ink
        spaceViews.values.forEach { $0.setTitleInk(ink) }
    }

    private var darkRows: [Bool] = []

    /// `fades`: the page moved or changed under the rows (a tab switch brings its inks at once).
    func updateLocalAppearance(fades: Bool = false) {
        // Revealed over the page, the sidebar has one ink (ArcChrome.updateGlass).
        let palette = chrome.palette, rows = superview is ArcSidebarOverlay ? [] : palette.glass?.darkRows ?? []
        guard !rows.isEmpty || !darkRows.isEmpty else { return }
        darkRows = rows
        func apply(_ view: NSView) {
            var appearance: NSAppearance?
            if !rows.isEmpty, bounds.height > 0 {
                // The page's rows beside the view: the mirror spreads the card over the window's height.
                let midY = convert(view.bounds, from: view).midY
                let fraction = min(1, max(0, midY / bounds.height))
                let index = min(rows.count - 1, max(0, Int(fraction * CGFloat(rows.count))))
                appearance = palette.appearance(dark: rows[index])
            }
            guard view.appearance?.name != appearance?.name else { return }
            if fades, view.appearance != nil, !view.isHidden, let layer = view.layer {
                // The row's old look dissolves into the new one, by itself.
                let fade = CATransition()
                fade.type = .fade
                // Quicker while the page scrolls fast: the boundary is past the row by then.
                fade.duration = abs(chrome.pageInk.drift) > 40 ? 0.07 : 0.15
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(fade, forKey: "ink")
            }
            view.appearance = appearance
        }
        for view in subviews where view !== pager && view !== favoritesView { apply(view) }
        for tile in tiles.values { apply(tile) }
        for case let space as ArcSpaceView in pager.subviews {
            space.forEachSidebarRow(visibleOnly: !rows.isEmpty, apply)
        }
    }

    // Swipe state
    private var swipeNeighbors: (previous: ArcSpaceView?, next: ArcSpaceView?) = (nil, nil)
    private(set) var isSwiping = false

    // Drag state
    private var favoritesGap: Int?
    private var hiddenTab: Tab?
    /// The panes of a split dragged by its row.
    private var hiddenSplit: [Tab] = []
    private var dragHidden: [Tab] { hiddenTab.map { [$0] } ?? hiddenSplit }

    init(chrome: ArcChrome) {
        self.chrome = chrome
        pill = ArcAddressPill(chrome: chrome)
        bottomBar = ArcBottomBar(chrome: chrome)
        downloadCard = ArcDownloadCard(chrome: chrome)
        super.init(frame: .zero)
        wantsLayer = true
        for button in [toggleButton, menuButton, videoDownload, searchTabs, backButton, forwardButton, reloadButton] {
            if chrome.model.isPrivate { button.tintColor = ArcColor.privateNavIcon }
            addSubview(button)
        }
        toggleButton.onClick = { [unowned self] in self.chrome.toggleSidebar() }
        menuButton.menuBuilder = { [unowned self] in AppMenu.build(controller: self.chrome.controller) }
        videoDownload.toolTip = "Download video"
        videoDownload.setAccessibilityElement(true)
        videoDownload.setAccessibilityRole(.button)
        videoDownload.setAccessibilityLabel("Download video")
        videoDownload.onClick = { [unowned self] in self.chrome.controller.downloadVideo() }
        videoDownload.onHoverEnter = { [unowned self] in self.chrome.controller.prewarmVideoDownload() }
        searchTabs.toolTip = "Search Tabs (⇧⌘A)"
        searchTabs.setAccessibilityElement(true)
        searchTabs.setAccessibilityRole(.button)
        searchTabs.setAccessibilityLabel("Search Tabs")
        searchTabs.onClick = { [unowned self] in
            BravePanels.showTabSearch(controller: self.chrome.controller, anchor: self.searchTabs)
        }
        searchTabs.onHoverEnter = { [unowned self] in
            TabSearch.prepare(tabs: self.model.allTabs)
        }
        backButton.onClick = { [unowned self] in self.model.selectedTab?.goBack() }
        forwardButton.onClick = { [unowned self] in self.model.selectedTab?.goForward() }
        reloadButton.onClick = { [unowned self] in
            guard let tab = self.model.selectedTab else { return }
            if tab.isLoading { tab.stop() } else { tab.reload() }
        }
        backButton.menuProvider = { [unowned self] in self.historyMenu(back: true) }
        forwardButton.menuProvider = { [unowned self] in self.historyMenu(back: false) }
        addSubview(pill)
        addSubview(favoritesView)
        pager.wantsLayer = true
        pager.layer?.masksToBounds = true
        addSubview(pager)
        addSubview(downloadCard)
        addSubview(bottomBar)
        addSubview(toast)
        downloadCard.isHidden = true
        downloadCard.onVisibilityChanged = { [weak self] in self?.needsLayout = true }
        registerForDraggedTypes([.arcTab, .arcGroup, .arcSplit, .URL, .fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview != nil { updateLocalAppearance() }
    }

    // MARK: Model sync

    func reloadAll() {
        reloadFavorites()
        syncSpace(animated: false)
        currentSpaceView?.reload()
        updateNavigation()
        pill.update()
        bottomBar.reload()
    }

    func structureChanged() {
        reloadFavorites()
        if !syncSpace(animated: true) { currentSpaceView?.reload(animated: !isSwiping) }
        // Hidden spaces reload when shown; meanwhile they let go of closed tabs.
        for view in spaceViews.values where view !== currentSpaceView { view.pruneRows() }
        updateNavigation()
        pill.update()
    }

    func selectionChanged() {
        if !syncSpace(animated: true) { currentSpaceView?.updateSelection() }
        updateFavoriteSelection()
        updateNavigation()
        pill.update()
        currentSpaceView?.scrollToSelected()
    }

    func spacesChanged() {
        // Drop views of deleted spaces.
        let ids = Set(model.spaces.map(\.id))
        for (id, view) in spaceViews where !ids.contains(id) {
            view.removeFromSuperview()
            spaceViews[id] = nil
        }
        spaceViews.values.forEach { $0.spaceChanged() }
        bottomBar.reload()
        syncSpace(animated: true)
    }

    func tabChanged(_ tab: Tab, _ field: Tab.Field) {
        switch field {
        case .hover, .blocked, .progress, .security, .navigation:
            break
        default:
            if let tile = tiles[ObjectIdentifier(tab)] {
                tile.update(field)
            } else {
                for view in spaceViews.values {
                    if let row = view.row(for: tab) { row.update(field); view.splitRow(for: tab)?.update(field); break }
                }
            }
        }
        guard tab === model.selectedTab else { return }
        switch field {
        case .navigation, .loading: updateNavigation()
        default: break
        }
        pill.tabChanged(field)
    }

    private func updateNavigation() {
        let tab = model.selectedTab
        videoDownload.isEnabled = VideoSource.webURL(tab?.webView?.url)
        backButton.isEnabled = tab?.canGoBack ?? false
        forwardButton.isEnabled = tab?.canGoForward ?? false
        reloadButton.isEnabled = tab != nil && !(tab?.isNewTabPage ?? true)
        reloadButton.setSymbol(tab?.isLoading == true ? "xmark" : "arrow.clockwise", size: tab?.isLoading == true ? 15 : 16)
    }

    private func historyMenu(back: Bool) -> NSMenu? {
        guard let list = model.selectedTab?.historyItems(back: back), !list.isEmpty else { return nil }
        let menu = NSMenu()
        for item in list.prefix(15) {
            let entry = NSMenuItem(title: item.title?.isEmpty == false ? item.title! : item.url.absoluteString,
                                   action: #selector(goToHistoryItem(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item
            entry.image = FaviconStore.shared.cachedIcon(for: item.url)
            menu.addItem(entry)
        }
        return menu
    }

    @objc private func goToHistoryItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? Tab.HistoryItem else { return }
        // Through the tab (as Brave's menu): a parked back page is swapped in, and the
        // navigation counts as the user's (address shown at once, loading state).
        model.selectedTab?.go(to: item)
    }

    // MARK: Favorites

    private func reloadFavorites() {
        var keep: [ObjectIdentifier: ArcFavoriteTile] = [:]
        for tab in model.favorites {
            let key = ObjectIdentifier(tab)
            let tile = tiles[key] ?? {
                let tile = ArcFavoriteTile(tab: tab, chrome: chrome)
                tile.accent = accent
                favoritesView.addSubview(tile)
                return tile
            }()
            keep[key] = tile
        }
        for (key, tile) in tiles where keep[key] == nil { tile.removeFromSuperview() }
        tiles = keep
        updateFavoriteSelection()
        needsLayout = true
    }

    private func updateFavoriteSelection() {
        guard !tiles.isEmpty else { return }
        let selected = model.selectedTab
        let highlights = ArcRowHighlights(chrome)
        for tile in tiles.values { tile.setCurrent(tile.tab === selected); tile.refreshState(highlights) }
    }

    private struct FavoritesPlan {
        var frames: [ObjectIdentifier: NSRect] = [:]
        var height: CGFloat = 0
        var columns = 1
        var tileWidth: CGFloat = 0
    }

    private func favoritesPlan(width: CGFloat, withGap: Bool) -> FavoritesPlan {
        var plan = FavoritesPlan()
        let visible = model.favorites.filter { $0 !== hiddenTab }
        let gap = withGap ? favoritesGap : nil
        let count = visible.count + (gap != nil ? 1 : 0)
        guard count > 0 else { return plan }
        let spacing = ArcMetrics.tileSpacing
        let maxColumns = width >= 4 * 38 + 3 * spacing ? 4 : 3
        plan.columns = min(count, maxColumns)
        plan.tileWidth = (width - CGFloat(plan.columns - 1) * spacing) / CGFloat(plan.columns)
        let rows = (count + plan.columns - 1) / plan.columns
        plan.height = CGFloat(rows) * ArcMetrics.tileHeight + CGFloat(rows - 1) * spacing
        var slot = 0
        for tab in visible {
            if slot == gap { slot += 1 }
            let column = slot % plan.columns, row = slot / plan.columns
            plan.frames[ObjectIdentifier(tab)] = NSRect(x: CGFloat(column) * (plan.tileWidth + spacing),
                                                        y: CGFloat(row) * (ArcMetrics.tileHeight + spacing),
                                                        width: plan.tileWidth, height: ArcMetrics.tileHeight)
            slot += 1
        }
        return plan
    }

    // MARK: Layout

    private var pagerTop: CGFloat = 0

    override func layout() {
        super.layout()
        layoutContent(animated: false)
    }

    private func layoutContent(animated: Bool) {
        let w = bounds.width, h = bounds.height
        let pad = ArcMetrics.padding
        let cy = ArcMetrics.navCenterY
        // Keep search and navigation reachable even at the 160 pt minimum.
        let start: CGFloat = isFullScreen ? pad : 74
        let available = w - start - pad
        let wantsVideo = VideoDownloadPrefs.showButton
        let slots = max(3, Int(available / 24))
        videoDownload.isHidden = !wantsVideo || slots < 4
        let required = videoDownload.isHidden ? 3 : 4
        menuButton.isHidden = slots < required + 1
        toggleButton.isHidden = slots < required + 2
        let controls = [toggleButton, menuButton, videoDownload, searchTabs, backButton, forwardButton].filter { !$0.isHidden }
        let size = min(28, floor(available / CGFloat(controls.count)))
        let space = max(0, available - size * CGFloat(controls.count))
        let gap = min(4, floor(space / CGFloat(controls.count - 2)))
        var x = w - pad
        for button in controls.reversed() {
            x -= size
            button.frame = NSRect(x: x, y: cy - 14, width: size, height: 28)
            if button !== forwardButton { x -= gap }
        }
        let pillY = ArcMetrics.pillTop
        reloadButton.frame = NSRect(x: forwardButton.frame.midX - 14, y: pillY + (ArcMetrics.pillHeight - 28) / 2,
                                    width: 28, height: 28)
        pill.frame = NSRect(x: pad, y: pillY, width: reloadButton.frame.minX - pad - 4, height: ArcMetrics.pillHeight)

        let favoritesWidth = w - pad * 2
        let plan = favoritesPlan(width: favoritesWidth, withGap: true)
        let favoritesTop = pill.frame.maxY + 8
        let apply = {
            self.favoritesView.frame = NSRect(x: pad, y: favoritesTop, width: favoritesWidth, height: plan.height)
            for (key, tile) in self.tiles {
                if let frame = plan.frames[key] {
                    if tile.isHidden { tile.frame = frame; tile.isHidden = false } else {
                        (animated ? tile.animator() : tile).frame = frame
                    }
                } else {
                    tile.isHidden = true
                }
            }
        }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                apply()
            }
        } else {
            apply()
        }
        // The space title row (36 pt, the list's first) starts one tile gap below
        // the favorites, or right under the pill without favorites (Arc's incognito).
        pagerTop = plan.height > 0 ? favoritesTop + plan.height + ArcMetrics.tileSpacing : pill.frame.maxY + 1

        let barY = h - ArcMetrics.bottomInset - ArcMetrics.bottomBarHeight
        bottomBar.frame = NSRect(x: 0, y: barY, width: w, height: ArcMetrics.bottomBarHeight)
        var pagerBottom = barY
        if !downloadCard.isHidden {
            let cardHeight = downloadCard.preferredHeight
            downloadCard.frame = NSRect(x: pad, y: barY - cardHeight - 4, width: w - pad * 2, height: cardHeight)
            pagerBottom = downloadCard.frame.minY - 4
        }
        let toastSize = toast.fittingSize
        toast.frame = NSRect(x: pad, y: pagerBottom - toastSize.height - 6, width: w - pad * 2, height: toastSize.height)
        let pagerFrame = NSRect(x: 0, y: pagerTop, width: w, height: max(0, pagerBottom - pagerTop))
        (animated ? pager.animator() : pager).frame = pagerFrame
        if !isSwiping && transitionViews.isEmpty {
            currentSpaceView?.frame = NSRect(origin: .zero, size: pagerFrame.size)
        }
        if !darkRows.isEmpty { updateLocalAppearance() }
    }

    // MARK: Spaces

    private func view(for space: Space) -> ArcSpaceView {
        if let view = spaceViews[space.id] { return view }
        let view = ArcSpaceView(space: space, chrome: chrome)
        view.setSidebar(self)
        view.setTitleInk(titleInk)
        spaceViews[space.id] = view
        return view
    }

    func spaceView(for space: Space) -> ArcSpaceView { view(for: space) }
    /// A favorite's tile (PointerPredictorGeometry).
    func favoriteTile(for tab: Tab) -> NSView? { tiles[ObjectIdentifier(tab)] }
    var currentSpace: ArcSpaceView? { currentSpaceView }

    /// Shows the model's current space; slides if it changed. Returns whether
    /// it switched.
    @discardableResult
    private func syncSpace(animated: Bool) -> Bool {
        let space = model.currentSpace
        guard space.id != displayedSpaceID else { return false }
        let oldIndex = model.spaces.firstIndex { $0.id == displayedSpaceID }
        let newIndex = model.currentSpaceIndex
        let incoming = view(for: space)
        incoming.reload()
        defer { updateLocalAppearance() }
        let outgoing = currentSpaceView
        displayedSpaceID = space.id
        currentSpaceView = incoming
        bottomBar.updateSelection()
        let size = pager.bounds.size
        guard animated, let outgoing, let oldIndex, outgoing !== incoming, size.width > 0 else {
            outgoing?.removeFromSuperview()
            incoming.frame = NSRect(origin: .zero, size: size)
            if incoming.superview !== pager { pager.addSubview(incoming) }
            return true
        }
        let direction: CGFloat = newIndex > oldIndex ? 1 : -1
        incoming.frame = NSRect(x: direction * size.width, y: 0, width: size.width, height: size.height)
        pager.addSubview(incoming)
        transitionViews = [outgoing, incoming]
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            outgoing.animator().frame.origin.x = -direction * size.width
            incoming.animator().frame.origin.x = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.transitionViews = []
                if outgoing !== self.currentSpaceView { outgoing.removeFromSuperview() }
                self.needsLayout = true
            }
        })
        return true
    }

    // MARK: Swipe between spaces

    /// Starts tracking a horizontal two-finger swipe; returns false if it
    /// does not apply.
    func beginSwipe(with event: NSEvent) -> Bool {
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled, model.spaces.count > 1, !isSwiping,
              transitionViews.isEmpty, let current = currentSpaceView else { return false }
        let index = model.currentSpaceIndex
        let spaces = model.spaces
        let previous = index > 0 ? view(for: spaces[index - 1]) : nil
        let next = index < spaces.count - 1 ? view(for: spaces[index + 1]) : nil
        let size = pager.bounds.size
        for neighbor in [previous, next].compactMap({ $0 }) {
            neighbor.reload()
            neighbor.frame = NSRect(origin: NSPoint(x: size.width * 2, y: 0), size: size)
            pager.addSubview(neighbor)
            updateLocalAppearance()
        }
        swipeNeighbors = (previous, next)
        isSwiping = true
        var willCommit = false
        // Positive amounts swipe content to the right (previous space).
        event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                              dampenAmountThresholdMin: next != nil ? -1 : 0,
                              max: previous != nil ? 1 : 0) { [weak self] amount, phase, isComplete, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if phase == .ended { willCommit = abs(amount) > 0.01 }
                if phase == .cancelled { willCommit = false }
                self.setSwipe(amount, current: current)
                if isComplete { self.finishSwipe(commit: willCommit && abs(amount) > 0.5, amount: amount, current: current) }
            }
        }
        return true
    }

    private func setSwipe(_ amount: CGFloat, current: ArcSpaceView) {
        let width = pager.bounds.width
        let x = round(amount * width)
        CATransaction.arcWithoutAnimation {
            current.frame.origin.x = x
            swipeNeighbors.previous?.frame.origin.x = x - width
            swipeNeighbors.next?.frame.origin.x = x + width
        }
    }

    private func finishSwipe(commit: Bool, amount: CGFloat, current: ArcSpaceView) {
        isSwiping = false
        let target = amount > 0 ? swipeNeighbors.previous : swipeNeighbors.next
        for neighbor in [swipeNeighbors.previous, swipeNeighbors.next].compactMap({ $0 }) where !(commit && neighbor === target) {
            neighbor.removeFromSuperview()
        }
        swipeNeighbors = (nil, nil)
        if commit, let target, let index = model.spaces.firstIndex(where: { $0 === target.space }) {
            current.removeFromSuperview()
            displayedSpaceID = target.space.id
            currentSpaceView = target
            target.frame = NSRect(origin: .zero, size: pager.bounds.size)
            bottomBar.updateSelection()
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            model.selectSpace(at: index)
        } else {
            current.frame = NSRect(origin: .zero, size: pager.bounds.size)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY), beginSwipe(with: event) { return }
        super.scrollWheel(with: event)
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) { arcDragWindow(with: event) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func showToast(_ text: String, action: (title: String, perform: () -> Void)? = nil) {
        toast.show(text, action: action)
        needsLayout = true
    }

    /// The toast's action, as a click on it does (self-test); its title, while it shows one.
    var toastActionTitle: String? { toast.actionTitle }
    func pressToastAction() { toast.pressAction() }

    func downloadsChanged() {
        let wasHidden = downloadCard.isHidden
        downloadCard.reload()
        bottomBar.updateDownloads()
        if wasHidden != downloadCard.isHidden { needsLayout = true }
    }

    // MARK: Drag destination

    /// Where a drop at `point` (sidebar coordinates) lands. The drag delegate
    /// and the self-test both go through this and `performDrop`.
    /// `dragged`: the tab being dragged (nil: a link, or a whole split).
    func dropTarget(at point: NSPoint, dragging dragged: Tab? = nil) -> ArcDropTarget? {
        guard let spaceView = currentSpaceView, point.y < bottomBar.frame.minY else { return nil }
        if point.y < pagerTop + 6 {
            let favorites = model.favorites.filter { $0 !== hiddenTab }
            guard favorites.count < ArcMetrics.maxFavorites || hiddenTab?.kind == .favorite else { return nil }
            let local = favoritesView.convert(point, from: self)
            let plan = favoritesPlan(width: favoritesView.bounds.width, withGap: false)
            var index = favorites.count
            if plan.columns > 0, plan.tileWidth > 0, !favorites.isEmpty {
                let pitchX = plan.tileWidth + ArcMetrics.tileSpacing
                let pitchY = ArcMetrics.tileHeight + ArcMetrics.tileSpacing
                let column = max(0, min(plan.columns - 1, Int((local.x + ArcMetrics.tileSpacing / 2) / pitchX)))
                let row = max(0, Int(local.y / pitchY))
                index = min(favorites.count, row * plan.columns + column)
                // Right half of a tile: after it.
                let within = local.x - CGFloat(column) * pitchX
                if within > plan.tileWidth / 2, index < favorites.count { index += 1 }
            }
            return .favorites(index)
        }
        return spaceView.dropTarget(at: spaceView.convert(point, from: self), dragging: dragged)
    }

    /// Drops a tab (moved) or a URL (opened) at `point`.
    @discardableResult
    func performDrop(tab: Tab?, url: URL?, at point: NSPoint) -> Bool {
        guard let target = dropTarget(at: point, dragging: tab) else { return false }
        lastTarget = nil
        favoritesGap = nil
        if let tab {
            // From another window's sidebar: the tab moves into this window first.
            if !model.contains(tab), !TabDragSession.transfer(tab, into: chrome.controller) { return false }
            if case .tab = target { return chrome.move(tab, to: target) }
            // A pill pulled out of its split's row: the tab leaves the split (one undo step with the
            // move) and, picked up from the front, stays in front on its own.
            if chrome.paneLeavingSplit === tab, chrome.splitGroup(for: tab) != nil {
                let wasSelected = tab === model.selectedTab
                chrome.controller.splits.detach(tab)
                let moved = chrome.move(tab, to: target)
                if wasSelected, model.contains(tab) { model.select(tab) }
                return moved
            }
            return chrome.move(tab, to: target)
        } else if let url {
            chrome.openDropped(url, at: target)
            return true
        }
        return false
    }

    private func draggedTab(_ info: NSDraggingInfo) -> Tab? {
        guard let text = info.draggingPasteboard.string(forType: .arcTab), let id = UUID(uuidString: text) else { return nil }
        return model.tab(id: id) ?? TabDragSession.tab(id: id, movableInto: chrome.controller)
    }

    private func droppedURL(_ info: NSDraggingInfo) -> URL? {
        URLDrop.url(from: info)   // web pages only from a page's drag
    }

    /// A group chip drag began (its group hides) or ended (nil).
    func setDragHiddenGroup(_ id: UUID?) {
        currentSpaceView?.setDraggedGroup(id, animated: true)
    }

    private func draggedGroup(_ info: NSDraggingInfo) -> TabGroup? {
        guard let text = info.draggingPasteboard.string(forType: .arcGroup), let id = UUID(uuidString: text) else { return nil }
        return chrome.draggedGroup(id: id)
    }

    /// Where a dragged group chip lands (sidebar coordinates): Today only.
    func groupDropTarget(at point: NSPoint) -> ArcDropTarget? {
        guard let spaceView = currentSpaceView, point.y >= pagerTop + 6, point.y < bottomBar.frame.minY else { return nil }
        return spaceView.groupDropTarget(at: spaceView.convert(point, from: self))
    }

    /// Drops a group at `point`: it moves there with all its tabs.
    @discardableResult
    func performGroupDrop(_ group: TabGroup, at point: NSPoint) -> Bool {
        lastTarget = nil
        guard case .today(let index)? = groupDropTarget(at: point) else { return false }
        return chrome.moveGroup(group, toTodayIndex: index)
    }

    func setDragHidden(_ tab: Tab?) {
        hiddenTab = tab
        hiddenSplit = []
        lastTarget = tab.flatMap { currentSpaceView?.sourceSlot(for: $0) }
        currentSpaceView?.setDragState(hidden: dragHidden, gap: lastTarget, animated: true)
        layoutContent(animated: true)
    }

    /// A split's row is being dragged: its panes leave the list, its slot stays open.
    func setDragHidden(split group: SplitGroup) {
        hiddenTab = nil
        hiddenSplit = group.tabs
        lastTarget = currentSpaceView?.sourceSlot(forSplit: group)
        currentSpaceView?.setDragState(hidden: hiddenSplit, gap: lastTarget, animated: true)
        layoutContent(animated: true)
    }

    private func draggedSplit(_ info: NSDraggingInfo) -> SplitGroup? {
        guard let text = info.draggingPasteboard.string(forType: .arcSplit), let id = UUID(uuidString: text) else { return nil }
        return chrome.splitGroup(id: id)
    }

    /// Where a split dragged by its row lands (sidebar coordinates): where a tab would, but
    /// never among the favorites.
    func splitDropTarget(at point: NSPoint) -> ArcDropTarget? {
        guard let target = dropTarget(at: point) else { return nil }
        if case .favorites = target { return nil }
        return target
    }

    /// Drops a split dragged by its row at `point`: its panes move there together.
    @discardableResult
    func performSplitDrop(_ group: SplitGroup, at point: NSPoint) -> Bool {
        guard let target = splitDropTarget(at: point) else { return false }
        lastTarget = nil
        favoritesGap = nil
        return chrome.moveSplit(group, to: target)
    }

    /// Opens the slot a drop would fill (nil closes it).
    func showGap(_ target: ArcDropTarget?) {
        var favorites: Int?
        if case .favorites(let index) = target { favorites = index }
        if favorites != favoritesGap {
            favoritesGap = favorites
            layoutContent(animated: true)
        }
        let spaceGap: ArcDropTarget? = favorites == nil ? target : nil
        currentSpaceView?.setDragState(hidden: dragHidden, gap: spaceGap, animated: true)
    }

    private var lastTarget: ArcDropTarget?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = convert(sender.draggingLocation, from: nil)
        if draggedSplit(sender) != nil {
            guard let target = splitDropTarget(at: point) else { lastTarget = nil; showGap(nil); return [] }
            lastTarget = target
            showGap(target)
            if let spaceView = currentSpaceView { spaceView.autoscroll(for: spaceView.convert(point, from: self)) }
            return .move
        }
        if draggedGroup(sender) != nil {
            guard let target = groupDropTarget(at: point) else { showGap(nil); return [] }
            if lastTarget != target {
                lastTarget = target
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            showGap(target)
            if let spaceView = currentSpaceView { spaceView.autoscroll(for: spaceView.convert(point, from: self)) }
            return .move
        }
        let tab = draggedTab(sender)
        guard tab != nil || droppedURL(sender) != nil, let target = dropTarget(at: point, dragging: tab) else {
            showGap(nil)
            return []
        }
        if lastTarget != target {
            // Reserve alignment feedback for crossing a group boundary.
            if case .group(let id, _) = target, currentSpaceView?.targetGroup != id {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            lastTarget = target
        }
        showGap(target)
        if let spaceView = currentSpaceView { spaceView.autoscroll(for: spaceView.convert(point, from: self)) }
        return tab != nil ? .move : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        lastTarget = nil
        showGap(nil)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let split = draggedSplit(sender) { return performSplitDrop(split, at: convert(sender.draggingLocation, from: nil)) }
        if let group = draggedGroup(sender) { return performGroupDrop(group, at: convert(sender.draggingLocation, from: nil)) }
        let tab = draggedTab(sender)
        return performDrop(tab: tab, url: tab == nil ? droppedURL(sender) : nil, at: convert(sender.draggingLocation, from: nil))
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        favoritesGap = nil
        currentSpaceView?.setDragState(hidden: dragHidden, gap: nil, animated: false)
        needsLayout = true
    }
}

extension ArcSidebarView {
    /// Only the rows' and favorites' highlight (ArcChrome.showSelectionEarly).
    func highlightSelection() {
        currentSpaceView?.updateSelection()
        updateFavoriteSelection()
    }
}

extension ArcChrome {
    /// BrowserChrome: the sidebar's highlight moves before a not-yet-loaded page is made.
    func showSelectionEarly() { sidebar.highlightSelection() }
}
