import AppKit

// Peek, the ⌃Tab switcher and the command bar are shared by every preset
// (UI/Shared); Arc styles them with its neutral palette (`sharedStyle`) and keeps
// these names for its sidebar code and self-test.

extension ArcChrome {
    // MARK: Peek

    var peek: PeekView? { controller.peekView }
    func shouldPeek(from tab: Tab, to url: URL) -> Bool { PeekPolicy.shouldPeek(from: tab, to: url, in: model) }
    static func siteKey(_ url: URL) -> String { PeekPolicy.siteKey(url) }
    func showPeek(_ tab: Tab, opener: Tab) { controller.showPeek(tab, opener: opener) }
    func closePeek(animated: Bool = true) { controller.closePeek(animated: animated) }
    func openPeekAsTab(split: Bool = false) { controller.openPeekAsTab(split: split) }

    // MARK: Recent tabs (⌃Tab)

    var switcher: TabSwitcher? { controller.tabSwitcher }
    func recentTabs(limit: Int = 5) -> [Tab] { controller.recentTabs(limit: limit) }
    /// The tab that was selected before the current one (the "Recent Tab Indicator").
    var previousTabID: UUID? { controller.previousTabID }
    func handleSwitcherKey(backward: Bool) { controller.handleSwitcherKey(backward: backward) }
    func finishSwitcher(commit: Bool) { controller.finishSwitcher(commit: commit) }

    // MARK: Command bar

    func showCommandBar(_ mode: CommandBarMode) { controller.showCommandBar(mode) }
    func dismissCommandBar(restoreFocus: Bool = true) { controller.dismissCommandBar(restoreFocus: restoreFocus) }
    func restoreWebFocus() { controller.restoreWebFocus() }
    var isCommandBarOpen: Bool { controller.commandBarView != nil }

    // MARK: Style and hooks (BrowserChrome)

    /// The shared overlays in Arc's look: white / graphite popovers matching the
    /// chrome (white or black, after the page in front), panes as rounded cards on
    /// it, the focused one ringed in the accent.
    var sharedStyle: SharedStyle {
        let accent = palette.accent
        let ring = accent.alphaComponent < 0.5 ? accent
            : NSColor.sharedDynamic(accent.withAlphaComponent(0.65), accent.withAlphaComponent(0.8))
        var style = SharedStyle(
            panelBackground: ArcColor.popoverBackground,
            panelBorder: ArcColor.scrimBorder, panelShadow: ArcColor.popoverShadow,
            textPrimary: ArcColor.barTextPrimary, textSecondary: ArcColor.barTextSecondary,
            placeholder: ArcColor.barPlaceholder, rowSelected: ArcColor.barRowSelected,
            hairline: ArcColor.barHairline, hintPill: ArcColor.hintPill, hintPillText: ArcColor.hintPillText,
            scrim: ArcColor.scrim, switcherRing: NSColor(arcHex: 0x458AFF), tilePlate: ArcColor.tabCurrent,
            tileGlyph: ArcColor.muted,
            pageBackground: .sharedDynamic(.white, NSColor(arcHex: 0x212222)),
            pageBorder: .sharedDynamic(NSColor(white: 0, alpha: 0.12), NSColor(white: 1, alpha: 0.08)),
            paneRadius: ArcMetrics.cardRadius, gutter: 8, splitPadding: 0, gutterColor: .clear,
            focusRing: ring, grip: ArcColor.sidebarForeground,
            peekScrim: .sharedDynamic(NSColor(white: 0, alpha: 0.22), NSColor(white: 0, alpha: 0.45)),
            peekButton: .sharedDynamic(.white, NSColor(arcHex: 0x3A3B3E)),
            peekButtonGlyph: .sharedDynamic(NSColor(white: 0, alpha: 0.72), NSColor(white: 1, alpha: 0.85)))
        style.splitGripSize = NSSize(width: 2, height: 24)
        style.commandBarLook = CommandBarLook(
            width: 766, topFromCenter: 168, panelRadius: 11, borderWidth: 1, inputHeight: 63,
            inputFont: .systemFont(ofSize: 18, weight: .medium), iconCenterX: 32, textX: 52, hairlineInset: 12,
            listPadding: 4, rowHeight: 50, rowInsetX: 10, rowInsetY: 2, rowRadius: 6,
            titleFont: .systemFont(ofSize: 13, weight: .medium), subtitleFont: .systemFont(ofSize: 13, weight: .medium),
            selectionFill: model.isPrivate ? ArcColor.barSelectionPrivate : ArcColor.barSelection,
            selectionText: .white, dimsPage: false, hintArrow: true, placeholder: "Search or Enter URL...")
        style.panelAppearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
        if palette.glass != nil {
            // Colorful sidebar: the ⌘T bar and the address popup take the page's color too.
            style.panelBackground = palette.background
        }
        if model.isPrivate {
            // Arc's incognito bar: graphite with light ink, whatever the appearance.
            style.panelBackground = NSColor(arcHex: 0x1C1C1C)
            style.panelBorder = NSColor(white: 1, alpha: 0.17)
            style.textPrimary = NSColor(white: 1, alpha: 0.80)
            style.textSecondary = NSColor(white: 1, alpha: 0.33)
            style.placeholder = NSColor(white: 1, alpha: 0.55)
            style.hairline = NSColor(white: 1, alpha: 0.08)
        }
        return style
    }

    func sharedFeaturesDidChange(_ change: SharedFeatureChange) {
        switch change {
        case .split: splitsChanged()
        case .peek: break
        case .commandBar:
            if !isCommandBarOpen { overlayMayHide() }
            // Arc lights up "+ New Tab" while the bar is open for a new tab.
            sidebar.currentSpace?.setNewTabActive(controller.commandBarView?.mode == .newTab)
        }
    }

    /// ⌘L with the sidebar on screen: the bar drops down from the address pill.
    func commandBarAnchor(for mode: CommandBarMode) -> NSView? {
        mode == .currentTab && isSidebarOnScreen ? sidebar.pill : nil
    }

    /// ⌘-clicked tabs for Add Split View (two or more), consumed.
    func takeTabsForSplit() -> [Tab] {
        let picked = multiSelectedTabs()
        guard picked.count >= 2 else { return [] }
        clearMultiSelection()
        return picked
    }

    func willActivateTab(_ tab: Tab) { clearMultiSelection() }

    /// New Space… opens Arc's name and icon editor; Rename Space… renames in the sidebar.
    func presentSpaceEditor(for space: Space?) -> Bool {
        if let space, isSidebarOnScreen {
            sidebar.spaceView(for: space).beginRename()
        } else {
            showSpaceEditor(for: space)
        }
        return true
    }
}
