import AppKit

/// Look of the components every preset shares (UI/Shared): split panes, Peek,
/// the command bar and the ⌃Tab switcher. `neutral` follows the system light/dark
/// colors; a chrome restyles them by returning its own from
/// `BrowserChrome.sharedStyle` (Arc: its neutral palette). Colors should be dynamic
/// (`NSColor.sharedDynamic`) so they follow the window's appearance.
@MainActor
struct SharedStyle {
    // Floating panels (command bar, ⌃Tab switcher).
    var panelBackground: NSColor
    /// Floating panels draw in this appearance (Arc: white or black with its chrome,
    /// which follows the page in front). nil: the window's.
    var panelAppearance: NSAppearance? = nil
    var panelBorder: NSColor
    var panelShadow: NSColor
    var textPrimary: NSColor
    var textSecondary: NSColor
    var placeholder: NSColor
    var rowSelected: NSColor
    var hairline: NSColor
    var hintPill: NSColor
    var hintPillText: NSColor
    /// Dims the page under the command bar.
    var scrim: NSColor
    /// The highlighted ⌃Tab tile's ring.
    var switcherRing: NSColor
    /// Plate behind a switcher tile's favicon.
    var tilePlate: NSColor
    /// A switcher tile's fallback glyph (no favicon). nil → `textSecondary`.
    var tileGlyph: NSColor? = nil

    // Pages (split panes, the Peek card).
    var pageBackground: NSColor
    var pageBorder: NSColor
    var paneRadius: CGFloat
    /// Space between split panes (and around them: `splitPadding`).
    var gutter: CGFloat
    var splitPadding: CGFloat
    /// Behind the panes. `.clear` lets the chrome show through (Arc).
    var gutterColor: NSColor
    var focusRing: NSColor
    var grip: NSColor
    /// The dimmed page behind a Peek.
    var peekScrim: NSColor
    var peekButton: NSColor
    var peekButtonGlyph: NSColor
    /// A preset's own command-bar geometry and type (nil: the shared default).
    var splitGripSize = NSSize(width: 3, height: 32)
    var commandBarLook: CommandBarLook? = nil

    static var neutral: SharedStyle {
        let dynamic = NSColor.sharedDynamic
        func rgba(_ white: CGFloat, _ alpha: CGFloat) -> NSColor { NSColor(white: white, alpha: alpha) }
        return SharedStyle(
            panelBackground: dynamic(NSColor(white: 0.99, alpha: 1), NSColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)),
            panelBorder: dynamic(rgba(0, 0.10), rgba(1, 0.16)),
            panelShadow: dynamic(rgba(0, 0.25), rgba(0, 0.7)),
            textPrimary: .labelColor,
            textSecondary: .secondaryLabelColor,
            placeholder: .placeholderTextColor,
            rowSelected: dynamic(rgba(0, 0.06), rgba(1, 0.08)),
            hairline: .separatorColor,
            hintPill: dynamic(rgba(0, 0.05), rgba(1, 0.10)),
            hintPillText: .controlAccentColor,
            scrim: dynamic(rgba(0, 0.10), rgba(0, 0.30)),
            switcherRing: .controlAccentColor,
            tilePlate: dynamic(.white, rgba(1, 0.16)),
            pageBackground: .textBackgroundColor,
            pageBorder: dynamic(rgba(0, 0.12), rgba(1, 0.10)),
            paneRadius: 6,
            gutter: 6,
            splitPadding: 4,
            gutterColor: .windowBackgroundColor,
            focusRing: .controlAccentColor,
            grip: .tertiaryLabelColor,
            peekScrim: dynamic(rgba(0, 0.22), rgba(0, 0.45)),
            peekButton: dynamic(.white, NSColor(srgbRed: 0.23, green: 0.23, blue: 0.24, alpha: 1)),
            peekButtonGlyph: dynamic(rgba(0, 0.72), rgba(1, 0.85)))
    }
}

/// Command-bar metrics a preset can override (Arc's, measured on Arc 1.174).
struct CommandBarLook {
    /// Panel width (clamped to the window), centred on the window, not the page.
    var width: CGFloat
    /// Panel top = window height / 2 − this.
    var topFromCenter: CGFloat
    var panelRadius: CGFloat
    var borderWidth: CGFloat
    var inputHeight: CGFloat
    var inputFont: NSFont
    /// Leading icon centre and text start (input and rows share them).
    var iconCenterX: CGFloat
    var textX: CGFloat
    var hairlineInset: CGFloat
    var listPadding: CGFloat
    var rowHeight: CGFloat
    var rowInsetX: CGFloat
    /// The selection fill is this much shorter than the row, top and bottom.
    var rowInsetY: CGFloat
    var rowRadius: CGFloat
    var titleFont: NSFont
    var subtitleFont: NSFont
    /// Selected row: solid fill with light text (nil: `rowSelected`).
    var selectionFill: NSColor?
    var selectionText: NSColor
    /// Dim the page under the bar.
    var dimsPage: Bool
    /// "Switch to Tab →" with an arrow plate instead of a hint pill.
    var hintArrow: Bool
    /// The input's placeholder for a new tab (nil: the shared one).
    var placeholder: String? = nil
}

extension NSColor {
    /// Light/dark pair resolved against the drawing appearance.
    static func sharedDynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }
}

/// What a shared component changed, for `BrowserChrome.sharedFeaturesDidChange`.
enum SharedFeatureChange {
    /// A split opened, closed, or its focused pane changed.
    case split
    /// The Peek opened or closed.
    case peek
    /// The command bar opened or closed.
    case commandBar
}

/// Behavior that differs between the sidebar preset (Arc) and the tab-strip
/// preset (Brave). Every check of `isSidebarStyle`
/// goes through one of these, so each difference is named and documented;
/// named after the behavior, not the preset.
extension Interface {
    /// New tabs go to the top of the list (Arc's Today section, newest first);
    /// tab strips append them at the end.
    var insertsNewTabsFirst: Bool { isSidebarStyle }
    /// Closing a pinned tab or a favorite only unloads it (it stays in Arc's
    /// sidebar); tab strips close it.
    var closingPinnedTabUnloads: Bool { isSidebarStyle }
    /// ⌘1…⌘9 pick favorites first (Arc), else the strip's tabs.
    var numberKeysPickFavorites: Bool { isSidebarStyle }
    /// Closing the window's last tab closes the window (tab strips); Arc keeps
    /// an empty window showing its sidebar.
    var closesWindowWithLastTab: Bool { !isSidebarStyle }
    /// A collapsed tab group keeps showing its selected tab (Dia's sidebar): collapsing it keeps
    /// the selection and selecting a tab in it doesn't expand it. Tab strips select a tab outside
    /// the group (Chromium).
    var collapsedGroupsShowSelectedTab: Bool { isSidebarStyle }
    /// ⌘T / ⌘L open the command bar (Arc has no New Tab Page or address field);
    /// tab strips open a New Tab Page / focus the address field. ⌘K opens the
    /// command bar in every preset.
    var newTabOpensCommandBar: Bool { isSidebarStyle }
    /// ⌃Tab opens the recent-tab switcher (Arc); tab strips keep ⌃Tab for the
    /// next tab and open the switcher with ⌃`.
    var controlTabShowsRecentTabs: Bool { isSidebarStyle }
    /// Idle background tabs are unloaded from memory (reloading when clicked) after
    /// `arcArchiveAfterHours`. Tabs stay open in the sidebar and are never closed automatically.
    var autoUnloadsTabs: Bool { isSidebarStyle }
    /// Has a bookmarks bar and tabs across the top. Arc shows favorites and tabs
    /// in its sidebar instead (always vertical).
    var hasTabStrip: Bool { !isSidebarStyle }
    /// Shows Kite's tab groups: chips in the tab strip, or colored groups among
    /// Arc's Today tabs (pinned tabs keep Arc's folders). Same groups everywhere.
    var showsTabGroups: Bool { true }
}
