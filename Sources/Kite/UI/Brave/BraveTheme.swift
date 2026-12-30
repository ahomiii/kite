import AppKit

/// Brave's Leo color tokens (docs/brave-ui-spec.md §1.2, §7), as dynamic
/// NSColors that resolve for light/dark. Private windows use the purple-tinted
/// variants. Colors are created once and cached.
@MainActor
enum BraveTheme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(kiteHex: isDark ? dark : light, alpha: alpha)
        }
    }

    // Frame and surfaces
    static let frame = dynamic(0xE4E4E5, 0x1F1F23)
    static let toolbar = dynamic(0xFFFFFF, 0x39393B)
    static let activeTab = toolbar
    static let hoveredTab = dynamic(0xF2F2F3, 0x39393B)
    static let tabSeparator = dynamic(0xD0D0D1, 0x3C3C3F)
    static let pinnedTabStroke = dynamic(0xC9C9CA, 0x39393B)
    static let omnibox = dynamic(0xF2F2F3, 0x1C1C1D)
    static let omniboxFocused = dynamic(0xFFFFFF, 0x303032)
    static let popupRowHover = dynamic(0xF2F2F3, 0x464649)
    static let container = dynamic(0xFFFFFF, 0x1C1C1D)
    static let menu = dynamic(0xFFFFFF, 0x252527)

    // Text and icons
    static let textPrimary = dynamic(0x1C1C1D, 0xE4E4E5)
    static let textSecondary = dynamic(0x464649, 0xC9C9CA)
    static let textTertiary = dynamic(0x78787C, 0x909093)
    static let textInteractive = dynamic(0x434FCF, 0xBCC6F3)
    static let icon = dynamic(0x464649, 0xC9C9CA)
    static let iconSecondary = dynamic(0x909093, 0x5E5E62)
    static let iconInteractive = dynamic(0x434FCF, 0xBCC6F3)
    static let buttonHover = dynamic(0x000000, 0xFFFFFF, alpha: 0.06)

    // Lines
    static let dividerSubtle = dynamic(0xE4E4E5, 0x303032)
    static let dividerStrong = dynamic(0xC9C9CA, 0x464649)

    // Accent and brand
    static let accent = dynamic(0x434FCF, 0xBCC6F3)
    static let focusRing = NSColor(kiteHex: 0x5B67E8)
    static let throbber = NSColor(kiteHex: 0xD75526)
}

extension NSColor {
    /// A Brave/Chromium UI color. Chromium doesn't color-match its UI, so its hex
    /// values reach a Display P3 screen as is; tagging them Display P3 gives the
    /// same pixels (grays are identical either way; saturated colors such as the
    /// accent, group colors and the private purples would otherwise come out
    /// desaturated, e.g. #3871e0 → #4670d9).
    convenience init(kiteHex: UInt32, alpha: CGFloat = 1) {
        let hex = kiteHex
        self.init(displayP3Red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
