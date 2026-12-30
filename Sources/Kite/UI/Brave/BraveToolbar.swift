import AppKit
import WebKit

/// The toolbar row. Video download, tab search, back, forward, reload/stop and
/// bookmark star, evenly spaced; omnibox (Brave's centered "narrow" width rule),
/// downloads, private-window badge, app menu (no Wallet / Leo / VPN). Frame-based layout.
@MainActor
final class BraveToolbar: NSView {
    unowned let chrome: BraveChrome
    private var controller: BrowserWindowController { chrome.controller }
    var palette: BravePalette { didSet { applyPalette() } }

    static let height: CGFloat = 40
    var height: CGFloat { palette.style.toolbarHeight }
    let searchTabs: BraveButton
    let back: BraveButton
    let forward: BraveButton
    let reload: BraveButton
    let star: BraveButton
    let omnibox: BraveOmnibox
    let downloads: BraveDownloadsButton
    let videoDownload: BraveButton
    let appMenu: BraveButton
    private let privateBadge: BravePrivateBadge?
    private let separator = CALayer()
    private var isLoading = false
    private var downloadsListener: UUID?

    init(chrome: BraveChrome) {
        self.chrome = chrome
        let palette = chrome.palette
        self.palette = palette
        searchTabs = BraveButton(icon: .search, iconSize: 16, palette: palette, label: "Search Tabs")
        back = BraveButton(icon: .back, palette: palette, label: "Back")
        forward = BraveButton(icon: .forward, palette: palette, label: "Forward")
        reload = BraveButton(icon: .reload, palette: palette, label: "Reload")
        star = BraveButton(icon: .bookmark, palette: palette, label: "Bookmark this tab")
        omnibox = BraveOmnibox(chrome: chrome)
        downloads = BraveDownloadsButton(palette: palette)
        videoDownload = BraveButton(icon: .download, palette: palette, label: "Download video")
        appMenu = BraveButton(icon: .menu, palette: palette, label: palette.style.appMenuLabel)
        privateBadge = chrome.palette.isPrivate ? BravePrivateBadge() : nil
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(separator)
        for view in [videoDownload, searchTabs, back, forward, reload, omnibox, downloads, appMenu, star] as [NSView] { addSubview(view) }
        if let privateBadge { addSubview(privateBadge) }
        downloads.isHidden = true

        searchTabs.toolTip = "Search Tabs (⇧⌘A)"
        searchTabs.onClick = { [weak self] _ in
            guard let self else { return }
            BravePanels.showTabSearch(controller: self.controller, anchor: self.searchTabs)
        }
        searchTabs.onHoverEnter = { [weak self] in
            guard let self else { return }
            TabSearch.prepare(tabs: self.controller.model.allTabs)
        }
        back.longPressShowsMenu = true
        forward.longPressShowsMenu = true
        back.menuProvider = { [weak self] in self?.historyMenu(back: true) }
        forward.menuProvider = { [weak self] in self?.historyMenu(back: false) }
        back.onClick = { [weak self] event in self?.navigate(back: true, event: event) }
        forward.onClick = { [weak self] event in self?.navigate(back: false, event: event) }
        reload.onClick = { [weak self] event in
            guard let self, let tab = self.controller.model.selectedTab else { return }
            if self.isLoading { tab.stop() } else { tab.reload(bypassCache: event.modifierFlags.contains(.shift)) }
        }
        star.onClick = { [weak self] _ in
            guard let self, let tab = self.controller.model.selectedTab else { return }
            BravePanels.showBookmarkBubble(for: tab, controller: self.controller, anchor: self.star)
        }
        downloads.onClick = { [weak self] _ in
            guard let self else { return }
            BravePanels.showDownloads(controller: self.controller, anchor: self.downloads)
        }
        videoDownload.toolTip = "Download video"
        videoDownload.onClick = { [weak self] _ in self?.controller.downloadVideo() }
        videoDownload.onHoverEnter = { [weak self] in self?.controller.prewarmVideoDownload() }
        appMenu.onClick = { [weak self] _ in
            guard let self else { return }
            self.appMenu.popUp(BravePanels.appMenu(controller: self.controller))
        }
        downloadsListener = DownloadProgressMonitor.shared.addListener { [weak self] in self?.downloadsChanged() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func applyPalette() {
        for button in [searchTabs, back, forward, reload, star, downloads, videoDownload, appMenu] { button.palette = palette }
        omnibox.palette = palette
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.backgroundColor = palette.toolbar.cgColor
        withoutAnimation { separator.backgroundColor = palette.toolbarSeparator.cgColor }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let y: CGFloat = 6
        videoDownload.isHidden = !VideoDownloadPrefs.showButton
        let leading = [videoDownload, searchTabs, back, forward, reload, star].filter { !$0.isHidden }
        let pitch: CGFloat = 30   // the least room from one button to the next

        var right = bounds.width - 6
        appMenu.frame = NSRect(x: right - 28, y: y, width: 28, height: 28); right -= 30
        if let privateBadge {
            // Brave: a 32 × 22 outlined pill, 2 pt left of the menu button (measured).
            privateBadge.frame = NSRect(x: right - 32, y: 9, width: 32, height: 22); right -= 34
        }
        if !downloads.isHidden { downloads.frame = NSRect(x: right - 28, y: y, width: 28, height: 28); right -= 30 }
        right += 2

        // Brave's CalcLocationBarMargin (spec §2.1): proportional side margins,
        // max 1080 wide, then nudged toward the toolbar center.
        let leftEnd = 6 + pitch * CGFloat(leading.count - 1) + 28 + 9
        let rightStart = right - 9
        let width = bounds.width
        let p: CGFloat = width < 700 ? 0 : width < 850 ? 0.03 : width < 1000 ? 0.05 : 0.07
        var margin = (width * p).rounded(.down)
        let available = rightStart - leftEnd
        if available - 2 * margin > 1080 { margin = ((available - 1080) / 2).rounded(.down) }
        margin = max(0, min(margin, available / 2 - 50))
        var minX = leftEnd + margin
        var maxX = rightStart - margin
        let center = minX + ((maxX - minX) / 2).rounded(.down)
        let shift = min(max((width / 2).rounded(.down) - center, -margin), (margin * 0.25).rounded(.down))
        minX += shift; maxX += shift
        omnibox.frame = NSRect(x: minX.rounded(), y: 4, width: max(80, (maxX - minX).rounded()), height: 32)
        // The buttons share the room left of the omnibox evenly, the star last, up to a step where they still read as one row.
        let step = min(44, (omnibox.frame.minX - 9 - 28 - 6) / CGFloat(leading.count - 1))
        for (index, button) in leading.enumerated() {
            button.frame = NSRect(x: 6 + (step * CGFloat(index)).rounded(), y: y, width: 28, height: 28)
        }
        withoutAnimation { separator.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1) }
    }

    // MARK: State

    /// Full refresh for the selected tab (selection change).
    func show(_ tab: Tab?) {
        updateNavigation(tab)
        updateLoading(tab)
        updateBookmark(tab)
        omnibox.show(tab)
    }

    func update(_ tab: Tab, field: Tab.Field) {
        switch field {
        case .navigation: updateNavigation(tab)
        case .loading: updateLoading(tab); updateNavigation(tab)
        case .url: updateBookmark(tab); omnibox.show(tab); updateNavigation(tab)
        case .security: omnibox.show(tab)
        default: break
        }
    }

    private func updateNavigation(_ tab: Tab?) {
        videoDownload.isEnabled = VideoSource.webURL(tab?.webView?.url)
        back.isEnabled = tab?.canGoBack ?? false
        forward.isEnabled = tab?.canGoForward ?? false
        reload.isEnabled = tab != nil && !(tab?.isNewTabPage ?? true)
    }

    private func updateLoading(_ tab: Tab?) {
        let loading = tab?.isLoading ?? false
        guard loading != isLoading else { return }
        isLoading = loading
        reload.setIcon(loading ? .close : .reload, size: 20)
        reload.setAccessibilityLabel(loading ? "Stop loading" : "Reload")
    }

    func updateBookmark(_ tab: Tab?) {
        let bookmarked = BookmarkStore.shared.isBookmarked(tab?.url)
        star.setIcon(bookmarked ? .bookmarkAdded : .bookmark, size: 20)
        star.isActivated = bookmarked
        star.isEnabled = tab?.url != nil
    }

    // MARK: Back/forward

    private func navigate(back: Bool, event: NSEvent) {
        guard let tab = controller.model.selectedTab else { return }
        // ⌘-click opens the previous page in a new tab (Chrome).
        if event.modifierFlags.contains(.command), let item = tab.historyItems(back: back).first {
            controller.model.newTab(url: item.url, select: event.modifierFlags.contains(.shift), after: tab)
            return
        }
        if back { tab.goBack() } else { tab.goForward() }
    }

    private func historyMenu(back: Bool) -> NSMenu? {
        guard let items = controller.model.selectedTab?.historyItems(back: back), !items.isEmpty else { return nil }
        let menu = NSMenu()
        for item in items.prefix(15) {
            let title = item.title?.isEmpty == false ? item.title! : SuggestionEngine.display(item.url)
            let entry = NSMenuItem(title: title, action: #selector(goToHistoryItem(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item
            entry.image = FaviconStore.shared.cachedIcon(for: item.url) ?? BraveIcons.image(.globe, size: 16)
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let all = NSMenuItem(title: "Show Full History", action: #selector(showHistory), keyEquivalent: "y")
        all.target = self
        Shortcuts.remapHint(all)
        all.image = BraveIcons.image(.history, size: 16)
        menu.addItem(all)
        return menu
    }

    @objc private func goToHistoryItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? Tab.HistoryItem else { return }
        controller.model.selectedTab?.go(to: item)
    }

    @objc private func showHistory() {
        controller.openSettings(section: "history")
    }

    // MARK: Downloads

    /// Window closing / interface switch: stop listening.
    func teardown() {
        if let downloadsListener { DownloadProgressMonitor.shared.removeListener(downloadsListener) }
        downloadsListener = nil
    }

    /// Monitor tick (≤ 2 Hz while downloading, and on every DownloadManager change).
    private func downloadsChanged() {
        // Only this window's kind of downloads (private windows: their own group's).
        let visible = !DownloadManager.shared.items(visibleIn: controller.model).isEmpty
        if downloads.isHidden == visible {
            downloads.isHidden = !visible
            needsLayout = true
        }
        updateDownloadProgress()
    }

    func showDownloadsBubbleIfHidden() {
        downloadsChanged()
        layoutSubtreeIfNeeded()
        guard !downloads.isHidden, !DownloadsBubble.shared.isShown else { return }
        DownloadsBubble.shared.show(controller: controller, anchor: downloads)
    }

    private func updateDownloadProgress() {
        let active = DownloadManager.shared.items(visibleIn: controller.model).filter { !$0.finished && !$0.failed }
        guard !active.isEmpty else { downloads.progress = nil; return }
        if active.count == 1, let single = active[0].displayFraction {
            downloads.progress = max(0.02, single)
            return
        }
        let total = active.reduce(Int64(0)) { $0 + $1.totalBytes }
        let done = active.reduce(Int64(0)) { $0 + $1.completedBytes }
        downloads.progress = total > 0 ? max(0.02, min(1, Double(done) / Double(total))) : 0.02
    }
}

/// Private-window indicator next to the app menu (glasses in an outlined pill).
@MainActor
final class BravePrivateBadge: NSView {
    private let icon = IconLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        icon.set(.privateWindow, size: 16)
        layer?.addSublayer(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Private window")
        toolTip = "Private window"
    }

    convenience init() { self.init(frame: NSRect(x: 0, y: 0, width: 32, height: 22)) }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.borderColor = NSColor(kiteHex: 0x4F3486).cgColor
        withoutAnimation { icon.fillColor = NSColor.white.cgColor }
    }

    override func layout() {
        super.layout()
        withoutAnimation { icon.frame = CGRect(x: (bounds.width - 16) / 2, y: (bounds.height - 16) / 2, width: 16, height: 16) }
    }
}
