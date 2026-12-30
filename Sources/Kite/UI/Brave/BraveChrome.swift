import AppKit

/// The Brave interface (docs/brave-ui-spec.md): tab strip in the title bar,
/// toolbar with omnibox, bookmarks bar, and the purple private theme.
/// Lays out `controller.webContainer` below them.
@MainActor
class BraveChrome: BrowserChrome, PageInkHost {
    unowned let controller: BrowserWindowController
    let view: NSView
    private(set) var palette: BravePalette
    private(set) var strip: BraveTabStrip!
    private(set) var toolbar: BraveToolbar!
    private(set) var bookmarksBar: BraveBookmarksBar!
    /// "Colorful sidebar": the page's top edge, mirrored up under the bars and blurred, as the
    /// Vertical layout does with its sidebar (ArcSidebarGlass.swift).
    private let sheet = ArcPageSheet(edge: .top)
    private let glass = ArcSidebarGround(edge: .top)
    private(set) var pageInk: ArcPageInk!
    let inkEdge = PageEdge.top
    var model: BrowserModel { controller.model }
    var inkView: NSView { view }
    var mirrorDepth: CGFloat { sheet.zone }
    /// The bars span every pane of a split: they follow the focused one.
    var inkTab: Tab? { model.selectedTab }
    private var isColorful = false
    private var websiteDarkModeEnabled = WebsiteDarkMode.enabled
    private var observers: [NSObjectProtocol] = []
    private var installed = false
    private var alwaysShowBookmarks = Preferences.shared.showBookmarksBar
    private var isFullScreen = false

    required init(controller: BrowserWindowController) {
        self.controller = controller
        palette = BravePalette(isPrivate: controller.model.isPrivate, style: .brave)
        view = BraveRootView()
        (view as! BraveRootView).chrome = self
        strip = BraveTabStrip(chrome: self)
        toolbar = BraveToolbar(chrome: self)
        bookmarksBar = BraveBookmarksBar(chrome: self)
        pageInk = ArcPageInk(chrome: self)
        glass.isHidden = true
        for bar in [strip, toolbar, bookmarksBar] as [NSView] { bar.appearance = palette.appearance }
    }

    // MARK: BrowserChrome

    func didInstall() {
        installed = true
        let web = controller.webContainer
        web.autoresizingMask = []
        sheet.addSubview(web)
        view.addSubview(sheet)
        view.addSubview(glass)
        view.addSubview(bookmarksBar)
        view.addSubview(toolbar)
        view.addSubview(strip)
        isFullScreen = view.window?.isFullScreenPresentation ?? false
        // Tab moves keyboard focus through the toolbar buttons (Full Keyboard Access).
        view.window?.autorecalculatesKeyViewLoop = true
        // …but no initial key view: AppKit would focus the omnibox (selecting the URL)
        // when a window built with a page tab orders in. The page or the NTP's
        // omnibox focus is decided by `selectionChanged`.
        view.window?.initialFirstResponder = view
        bookmarksBar.isHidden = !bookmarksBarVisible
        layout()
        updateWindowActive()
        isColorful = pageInk.isOn
        // Another interface (Arc) may have reordered tabs: groups must be contiguous again.
        controller.model.normalizeGroups()
        strip.reload(animated: false)
        selectionChanged(focusNTP: false)

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.preferencesChanged() }
        })
        observers.append(center.addObserver(forName: .arcSidebarSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pageInk.isOn != self.isColorful || self.palette.tint != Preferences.shared.horizontalTint else { return }
                self.isColorful = self.pageInk.isOn
                self.refreshColors()
            }
        })
        if let window = view.window {
            // Active / inactive frame (Chromium dims the chrome's icons and tab titles).
            for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateWindowActive() }
                })
            }
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                observers.append(center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateWindowActive() }
                })
            }
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                         NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated { self?.fullScreenChanged(note.name) }
                })
            }
        }
        BookmarkStore.shared.observe(self) { [weak self] in
            guard let self, self.installed else { return }
            self.toolbar.updateBookmark(self.controller.model.selectedTab)
            self.updateBookmarksBarVisibility()
        }
        #if DEBUG
        BraveSelfTest.runIfRequested(self)
        BraveGlassSelfTest.runIfRequested(self)
        BraveDemo.runIfRequested(controller.model)
        layoutProbe()
        #endif
    }

    #if DEBUG
    /// `open -g --env KITE_LAYOUT_PROBE=<png> --stdout <file> build/Kite.app`: a normal
    /// launch prints where the chrome laid out its parts and renders the window
    /// in-process to <png> (works with the display asleep, unlike screencapture).
    private func layoutProbe() {
        guard let path = ProcessInfo.processInfo.environment["KITE_LAYOUT_PROBE"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.installed, let window = self.view.window, let content = window.contentView else { return }
            print("LAYOUT PROBE: brave strip=\(self.strip.frame) hidden=\(self.strip.isHidden) tabs=\(self.strip.layers.count) "
                  + "toolbar=\(self.toolbar.frame) back=\(self.toolbar.back.frame.minX) page=\(self.controller.webContainer.frame) "
                  + "subviews=\(self.view.subviews.map { String(describing: type(of: $0)) }) active=\(NSApp.isActive)")
            fflush(stdout)
            guard let layer = content.layer else { return }
            let scale = window.backingScaleFactor, size = content.bounds.size
            guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.scaleBy(x: scale, y: scale)
            if content.isFlipped { context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1) }
            layer.render(in: context)
            if let image = context.makeImage() {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }
    #endif

    func willUninstall() {
        installed = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        toolbar.omnibox.hidePopup()
        toolbar.teardown()
        pageInk.leave()
        BravePanels.showHoverCard(for: nil, anchor: nil)
        controller.webContainer.removeFromSuperview()
        controller.browserWindow.trafficLightsX = nil
        controller.browserWindow.titlebarHeight = nil
    }

    func handle(_ event: ModelEvent) {
        guard installed else { return }
        switch event {
        case .structure:
            controller.model.normalizeGroups()
            strip.reload(animated: true)
            pageInk.prune()
        case .selection:
            selectionChanged(focusNTP: true)
        case .tab(let tab, let field):
            pageInk.tabChanged(tab, field)
            if field == .hover || field == .progress { return }
            strip.update(tab, field: field)
            if tab === controller.model.selectedTab {
                toolbar.update(tab, field: field)
                if field == .url { updateBookmarksBarVisibility() }
            }
        case .spaces:
            break
        }
    }

    func focusAddressBar() { toolbar.omnibox.focus() }

    func newTabRequested() { controller.openNewTabPage() }

    /// Brave in Kite has no sidebar or side panel (View ▸ Toggle Sidebar is hidden).
    func toggleSidebar() {}

    func newTabPage(for tab: Tab) -> NSView? { BravePanels.newTabPage(for: tab, controller: controller) }

    // MARK: Hooks for other features

    // MARK: Tab groups and cross-window tab drags

    func renameGroup(_ group: TabGroup) { strip.renameGroup(group) }

    func newTab(in group: TabGroup) {
        let tab = controller.model.newTab(url: nil, select: false)
        controller.model.add(tab, to: group)
        controller.model.select(tab)
        focusAddressBar()
    }

    /// Where a tab torn off another window would land if dropped at `point`
    /// (screen coordinates): an index into the current space's tabs, or nil
    /// when the point is not over this window's tab strip.
    func dropIndex(atScreenPoint point: NSPoint) -> Int? {
        guard installed, let window = view.window, window.isVisible else { return nil }
        let local = window.convertPoint(fromScreen: point)
        let rect = strip.convert(strip.bounds, to: nil).insetBy(dx: 0, dy: -10)
        return rect.contains(local) ? strip.insertionIndex(atWindowX: local.x) : nil
    }

    // MARK: Colors

    func sharedFeaturesDidChange(_ change: SharedFeatureChange) {
        if change == .split {
            refreshColors()
            strip.layoutTabs(animated: false)
        }
    }

    /// Re-reads what the bars' color comes from and applies it, in the same transaction as the
    /// page it belongs to.
    func refreshColors() {
        guard installed else { return }
        pageInk.update()
        applyPalette()
    }

    /// The color mode or "Force dark mode" changed: pages may take other colors.
    func pageColorsChanged() {
        guard installed else { return }
        pageInk.appearanceChanged()
        refreshColors()
    }

    private var glassColors: BravePalette.Glass? {
        guard pageInk.isOn, let tab = controller.model.selectedTab else { return nil }
        let edge: ArcRGB, isDark: Bool
        if tab.isNewTabPage {
            edge = Wallpaper.topColor
            isDark = ArcGlassRead.make([edge], splits: false).isDark
        } else if pageInk.isActive, !pageInk.rows.isEmpty {
            edge = .average(pageInk.rows)
            isDark = pageInk.read.isDark
        } else {
            return nil
        }
        return BravePalette.Glass(isDark: isDark, ground: (isDark ? ArcGlassMap.dark : .light)(edge))
    }

    func applyPalette() {
        guard installed else { return }
        let old = palette.glass, new = glassColors
        let tintChanged = palette.tint != Preferences.shared.horizontalTint
        palette.tint = Preferences.shared.horizontalTint
        palette.glass = new
        if tintChanged || old?.isDark != new?.isDark {
            for bar in [strip, toolbar, bookmarksBar] as [NSView] { bar.appearance = palette.appearance }
            bookmarksBar.palette = palette
        }
        // The group chips and the focused address field are mixed with the ground's color.
        let sameGround = old == nil && new == nil || (old.flatMap { a in new.map { a.ground.near($0.ground, 0.02) } } ?? false)
        if tintChanged || old?.isDark != new?.isDark || !sameGround {
            strip.palette = palette
            toolbar.palette = palette
        } else {
            palette.glass = old
        }
        updateGlass()
    }

    private func updateGlass() {
        let shown = palette.glass != nil, split = controller.splitsIfLoaded?.visible != nil
        // Two pages side by side have no one edge: the bars take the focused page's color, flat.
        let mirrors = shown && !split && !PageFullscreen.shared.isActive
        sheet.set(card: controller.webContainer.frame, mirrors: mirrors)
        glass.isHidden = !mirrors
        if let colors = palette.glass { glass.set(colors.isDark ? .dark : .light) }
        withoutAnimation { view.layer?.backgroundColor = palette.glass?.ground.color.cgColor }
    }

    // MARK: State

    #if DEBUG
    /// Screenshots of background test windows: `-KiteBraveActive YES` draws them as active.
    private static let forceActive = LaunchArguments.bool("KiteBraveActive")
    #else
    private static let forceActive = false
    #endif

    /// Whether the window draws as active: Chromium's frame is active while its
    /// window is the main window of the active app (its bubbles don't change that).
    var isWindowActive: Bool {
        Self.forceActive || (NSApp.isActive && (view.window?.isMainWindow ?? false))
    }

    func updateWindowActive() {
        let active = isWindowActive
        guard palette.isWindowActive != active else { return }
        palette.isWindowActive = active
        strip.palette = palette
        toolbar.palette = palette
    }

    private func selectionChanged(focusNTP: Bool) {
        let tab = controller.model.selectedTab
        // Selecting a tab inside a collapsed group expands it (Chrome).
        if let tab, let group = controller.model.group(for: tab), group.isCollapsed {
            DispatchQueue.main.async { [weak self] in self?.controller.model.setCollapsed(group, false) }
        }
        strip.selectionChanged()
        toolbar.show(tab)
        updateBookmarksBarVisibility()
        refreshColors()
        if focusNTP, let tab, tab.isNewTabPage, view.window?.isKeyWindow ?? true {
            toolbar.omnibox.focus()
        } else if toolbar.omnibox.isFocused, let window = view.window {
            // Omnibox edits are per tab: switching to a page gives focus to the page.
            window.makeFirstResponder(tab?.webView ?? window.contentView)
        }
    }

    /// On every page by default ("Show bookmarks bar", on unless turned off), else on the
    /// New Tab Page as in Brave; either way only when it has bookmarks (no empty bar with
    /// a "place your bookmarks here" nag).
    private var bookmarksBarVisible: Bool {
        !bookmarksBar.isEmpty && (alwaysShowBookmarks || (controller.model.selectedTab?.isNewTabPage ?? false))
    }

    private func updateBookmarksBarVisibility() {
        let visible = bookmarksBarVisible
        if bookmarksBar.isHidden == visible {
            bookmarksBar.isHidden = !visible
            layout()
        }
    }

    private func preferencesChanged() {
        toolbar.needsLayout = true
        if websiteDarkModeEnabled != WebsiteDarkMode.enabled {
            websiteDarkModeEnabled = WebsiteDarkMode.enabled
            pageColorsChanged()
        }
        let prefs = Preferences.shared
        guard prefs.showBookmarksBar != alwaysShowBookmarks else { return }
        alwaysShowBookmarks = prefs.showBookmarksBar
        bookmarksBar.isHidden = !bookmarksBarVisible
        layout()
    }

    private func fullScreenChanged(_ name: Notification.Name) {
        isFullScreen = name == NSWindow.willEnterFullScreenNotification || name == NSWindow.didEnterFullScreenNotification
        layout()
    }

    // MARK: Layout

    func layout() {
        guard installed else { return }
        let bounds = view.bounds
        let width = bounds.width
        let window = controller.browserWindow
        // Titlebar = 40 pt top row: AppKit centers the traffic lights in it (spec §1.1, like Chromium).
        if window.titlebarHeight != 40 {
            window.trafficLightsX = (13, 23)   // Brave measured: close centered at x 20, pitch 23
            window.titlebarHeight = 40
        }
        if window.trafficLightsHidden { window.trafficLightsHidden = false }

        // Toolbar row (40) plus its 1 pt bottom separator: the page starts at 81 (measured).
        let toolbarHeight = toolbar.height + 1
        strip.leadingInset = isFullScreen && window.edgeFullScreen == nil ? 8 : 89
        window.edgeFullScreen?.placeButtons(in: strip, centerY: BraveTabStrip.height / 2)
        strip.frame = NSRect(x: 0, y: 0, width: width, height: BraveTabStrip.height)
        toolbar.frame = NSRect(x: 0, y: BraveTabStrip.height, width: width, height: toolbarHeight)
        var y = BraveTabStrip.height + toolbarHeight
        if !bookmarksBar.isHidden {
            bookmarksBar.frame = NSRect(x: 0, y: y, width: width, height: BraveBookmarksBar.height)
            y += BraveBookmarksBar.height
        }
        sheet.frame = bounds
        controller.webContainer.frame = NSRect(x: 0, y: y, width: width, height: max(0, bounds.height - y))
        glass.frame = NSRect(x: 0, y: 0, width: width, height: y)
        updateGlass()
    }
}

/// Flipped root view that lays out the Chromium-style chrome.
@MainActor
final class BraveRootView: NSView {
    weak var chrome: BraveChrome?
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func layout() {
        super.layout()
        chrome?.layout()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        chrome?.pageColorsChanged()
    }
}
