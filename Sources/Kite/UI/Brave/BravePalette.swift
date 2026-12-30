import AppKit

/// Colors of the Brave window chrome. Normal windows follow light/dark
/// (`BraveTheme` tokens plus a few values measured from Brave's own pixels);
/// private windows use Brave's purple private theme (Leo `private-window`
/// ramp, measured: frame 10, toolbar 20, icons 70) on a dark appearance.
@MainActor
struct BravePalette {
    let isPrivate: Bool
    let style: ChromiumStyle
    /// False while the window is not the active (main) window: like Chromium's
    /// inactive frame, toolbar icons drop to 40 %, the strip's "+" / tab-search
    /// icons to 32 % (dark 38 %) and tab titles / close buttons to 75 % (measured in Brave).
    var isWindowActive = true
    /// "Colorful sidebar" (Settings ▸ Appearance): the bars lie on the page's own colors
    /// (`ArcSidebarGround`), with light or dark ink. nil: the flat colors below.
    var glass: Glass?
    var tint: SpaceColor = .gray
    private var fixedGround: NSColor? {
        guard !isPrivate, !tint.isNeutral else { return nil }
        return NSColor(name: nil) { [tint] appearance in
            tint.ground(dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        }
    }

    struct Glass: Equatable {
        var isDark: Bool
        /// The ground's mean color, for what cannot be translucent (group chips, a split's bars).
        var ground: ArcRGB
    }

    init(isPrivate: Bool, style: ChromiumStyle = .brave) {
        self.isPrivate = isPrivate
        self.style = style
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1, darkAlpha: CGFloat? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(kiteHex: isDark ? dark : light, alpha: isDark ? (darkAlpha ?? alpha) : alpha)
        }
    }

    // Measured in docs/brave-ui-screens (Chromium's tab/toolbar foregrounds are Google greys).
    static let tabForeground = dynamic(0x3C4043, 0xFFFFFF)
    static let inactiveTabForeground = dynamic(0x3C4043, 0xFFFFFF, alpha: 0.7)
    static let toolbarIcon = dynamic(0x5F6368, 0xF1F3F4)
    static let toolbarIconDisabled = dynamic(0x5F6368, 0xF1F3F4, alpha: 0.4)
    static let defaultFavicon = dynamic(0x5F6368, 0x9AA0A6)
    static let buttonHover = dynamic(0x000000, 0x000000, alpha: 0.05, darkAlpha: 0.25)
    static let buttonPressed = dynamic(0x000000, 0x000000, alpha: 0.10, darkAlpha: 0.40)
    static let stripButtonHover = dynamic(0xC9C9CA, 0x464649, alpha: 0.5, darkAlpha: 0.6)
    static let closeHover = dynamic(0x000000, 0xFFFFFF, alpha: 0.08, darkAlpha: 0.12)
    static let urlHost = dynamic(0x1C1C1D, 0xE4E4E5)
    static let urlPath = dynamic(0x464649, 0xC9C9CA)

    // Private window ramp.
    // Measured in Brave 1.100's private window (build/design/brave/ref/private*.png).
    private static let p10 = NSColor(kiteHex: 0x1E1628)
    private static let p15 = NSColor(kiteHex: 0x281C35)
    private static let p20 = NSColor(kiteHex: 0x302541)
    private static let p25 = NSColor(kiteHex: 0x3B2A4F)
    private static let p70 = NSColor(kiteHex: 0xAC99F4)
    private static let p80 = NSColor(kiteHex: 0xCBC0F8)
    private static let p95 = NSColor(kiteHex: 0xF5F0FC)
    private static let privateInactiveTitle = NSColor(kiteHex: 0x958DB6)
    private static let privateURLPath = NSColor(kiteHex: 0x848089)

    /// Appearance the chrome views use (private windows are always dark; on the glass, the ink's side).
    var appearance: NSAppearance? {
        if isPrivate { return NSAppearance(named: .darkAqua) }
        return glass.flatMap { NSAppearance(named: $0.isDark ? .darkAqua : .aqua) }
    }

    private func pick(_ bravePrivate: @autoclosure () -> NSColor, _ brave: @autoclosure () -> NSColor,
                      glass onGlass: (light: CGFloat, dark: CGFloat)? = nil) -> NSColor {
        if let glass, let onGlass { return NSColor(white: glass.isDark ? 1 : 0, alpha: glass.isDark ? onGlass.dark : onGlass.light) }
        return isPrivate ? bravePrivate() : brave()
    }
    /// The address field while typing and its suggestions on a dark page: the page's color, deeper,
    /// and still off a black page. Opaque: the suggestions lie over the page.
    private var deepGround: NSColor? {
        guard let glass, glass.isDark else { return nil }
        let c = glass.ground
        return ArcRGB(c.r * 0.6 + 0.08, c.g * 0.6 + 0.08, c.b * 0.6 + 0.08).color
    }

    // On the glass the ink has the sidebar's opacities (`ArcColor`): at least 4.5:1 on any page.
    var frame: NSColor { glass != nil ? .clear : fixedGround ?? pick(Self.p10, BraveTheme.frame) }
    /// What lies under the group chips: the frame, or the glass's mean color.
    var groupGround: NSColor { glass?.ground.color ?? frame }
    var toolbar: NSColor { glass != nil ? .clear : fixedGround ?? pick(Self.p20, BraveTheme.toolbar) }
    var activeTab: NSColor { pick(Self.p20, BraveTheme.activeTab, glass: (0.10, 0.17)) }
    var hoveredTab: NSColor { pick(Self.p15, BraveTheme.hoveredTab, glass: (0.05, 0.09)) }
    var tabSeparator: NSColor { pick(Self.p20, BraveTheme.tabSeparator, glass: (0.16, 0.18)) }
    var pinnedStroke: NSColor { pick(Self.p25, BraveTheme.pinnedTabStroke, glass: (0.12, 0.14)) }
    /// `color` with its alpha scaled by `alpha` while the window is inactive
    /// (resolved per appearance: the light/dark tokens are dynamic colors).
    private func inactive(_ color: NSColor, _ alpha: CGFloat, dark darkAlpha: CGFloat? = nil) -> NSColor {
        // The glass keeps its ink: dimmed, it would not read on every page.
        guard !isWindowActive, glass == nil else { return color }
        return NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.displayP3) ?? color }
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return resolved.withAlphaComponent(resolved.alphaComponent * (dark ? darkAlpha ?? alpha : alpha))
        }
    }

    var tabForeground: NSColor { inactive(pick(Self.p95, Self.tabForeground, glass: (0.94, 0.96)), 0.75) }
    var inactiveTabForeground: NSColor { inactive(pick(Self.privateInactiveTitle, Self.inactiveTabForeground, glass: (0.80, 0.84)), 0.75) }
    var stripIcon: NSColor { inactive(pick(Self.p95, Self.tabForeground, glass: (0.78, 0.82)), 0.32, dark: 0.38) }
    var toolbarIcon: NSColor {
        isWindowActive || glass != nil ? pick(Self.p70, Self.toolbarIcon, glass: (0.78, 0.82)) : toolbarIconDisabled
    }
    var toolbarIconDisabled: NSColor { pick(Self.p70.withAlphaComponent(0.4), Self.toolbarIconDisabled, glass: (0.32, 0.36)) }
    var toolbarIconActivated: NSColor { inactive(pick(Self.p80, BraveTheme.iconInteractive, glass: (1, 1)), 0.4) }
    var toolbarSeparator: NSColor { pick(NSColor(kiteHex: 0x4C3F6A), BraveTheme.dividerSubtle, glass: (0, 0)) }
    var buttonHover: NSColor { pick(NSColor(white: 1, alpha: 0.08), Self.buttonHover, glass: (0.08, 0.12)) }
    var buttonPressed: NSColor { pick(NSColor(white: 1, alpha: 0.14), Self.buttonPressed, glass: (0.14, 0.20)) }
    /// "+" / tab-search ink drop on the frame color (spec §1.2).
    var stripButtonHover: NSColor { pick(NSColor(white: 1, alpha: 0.08), Self.stripButtonHover, glass: (0.08, 0.12)) }
    var omnibox: NSColor { pick(Self.p10, BraveTheme.omnibox, glass: (0.06, 0.08)) }
    var omniboxFocused: NSColor { deepGround ?? pick(Self.p15, BraveTheme.omniboxFocused) }
    var omniboxText: NSColor { pick(.white, Self.urlHost, glass: (0.94, 0.96)) }
    var omniboxPath: NSColor { pick(Self.privateURLPath, Self.urlPath, glass: (0.76, 0.78)) }
    var omniboxIcon: NSColor { pick(.white, Self.urlHost, glass: (0.94, 0.96)) }
    var focusRing: NSColor { pick(Self.p80, BraveTheme.focusRing) }
    var popup: NSColor { deepGround ?? pick(Self.p15, BraveTheme.omniboxFocused) }
    var popupRow: NSColor { deepGround?.blended(withFraction: 0.12, of: .white) ?? pick(Self.p25, BraveTheme.popupRowHover) }
    var popupText: NSColor { pick(.white, BraveTheme.textPrimary) }
    var popupSecondary: NSColor { pick(Self.p80, BraveTheme.textSecondary) }
    var popupURL: NSColor { pick(Self.p70, BraveTheme.textInteractive) }
    var popupIcon: NSColor { pick(Self.p80, BraveTheme.icon) }
    var textPrimary: NSColor { pick(.white, BraveTheme.textPrimary, glass: (0.90, 0.92)) }
    var textSecondary: NSColor { pick(Self.p80, BraveTheme.textSecondary) }
    var link: NSColor { pick(Self.p70, BraveTheme.textInteractive) }
    var defaultFavicon: NSColor { pick(NSColor(kiteHex: 0x9AA0A6), Self.defaultFavicon, glass: (0.72, 0.78)) }
    var closeHover: NSColor { pick(NSColor(white: 1, alpha: 0.12), Self.closeHover, glass: (0.10, 0.16)) }
    var throbber: NSColor { BraveTheme.throbber }
}

extension NSView {
    /// A dynamic color resolved for this view's appearance, for CALayer use.
    @MainActor
    func cg(_ color: NSColor) -> CGColor {
        var result = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { result = color.cgColor }
        return result
    }
}

/// Runs `body` with implicit layer animations off (layout, state swaps).
@MainActor
func withoutAnimation(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

/// Runs `body` with implicit layer animations of the given duration.
@MainActor
func animateLayers(_ duration: CFTimeInterval, _ body: () -> Void, completion: (() -> Void)? = nil) {
    CATransaction.begin()
    CATransaction.setAnimationDuration(duration)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
    CATransaction.setCompletionBlock(completion)
    body()
    CATransaction.commit()
}
