import AppKit

/// The fixed colors a space can have (Zen-style spaces, no free color picker). The one
/// place Kite's space palette lives: the space editor, the sidebar's ground, the space
/// icons, the agent tool and onboarding read it from here.
///
/// `gray` is the neutral chrome (white or black, as before spaces had colors): spaces
/// from older sessions and the first space of a new window start with it.
///
/// Every color has an ink (its icon, swatch and ring color, one per mode) and a
/// ground: the sidebar's background, the neutral chrome with a little of the ink mixed
/// in. The sidebar's text inks (`ArcColor`) keep at least 4.5:1 on every ground in
/// both modes (ArcSelfTest checks it).
enum SpaceColor: String, CaseIterable, Codable {
    case gray, blue, teal, green, yellow, orange, red, pink, purple

    /// What menus and the editor call it.
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// No tint: the plain white or black chrome.
    var isNeutral: Bool { self == .gray }

    /// sRGB ink for (light, dark) mode: the swatch, the space's icon, the selection ring.
    var inkHex: (light: UInt32, dark: UInt32) {
        switch self {
        case .gray: (0x7A7A80, 0xA1A1A8)
        case .blue: (0x2F6BE6, 0x74A0FF)
        case .teal: (0x0B8A80, 0x45C4B5)
        case .green: (0x27873F, 0x62C97D)
        case .yellow: (0x9A7100, 0xEDBE45)
        case .orange: (0xD2570F, 0xFF9B5C)
        case .red: (0xD63A3A, 0xFF7A75)
        case .pink: (0xCF3F86, 0xFF7DBA)
        case .purple: (0x7B4FD8, 0xAE8CFF)
        }
    }

    func ink(dark: Bool) -> NSColor { NSColor(spaceHex: dark ? inkHex.dark : inkHex.light) }

    /// The ink as a color that follows the drawing appearance.
    var ink: NSColor {
        let pair = inkHex
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(spaceHex: pair.dark) : NSColor(spaceHex: pair.light) }
    }

    /// `ink` at an alpha for (light, dark) mode, following the drawing appearance.
    func ink(alpha: (light: CGFloat, dark: CGFloat)) -> NSColor {
        let pair = inkHex
        return NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(spaceHex: pair.dark).withAlphaComponent(alpha.dark)
                : NSColor(spaceHex: pair.light).withAlphaComponent(alpha.light)
        }
    }

    /// The neutral chrome each ground starts from (`ArcPalette.light` / `.dark`).
    static let neutralGround: (light: UInt32, dark: UInt32) = (0xF6F6F7, 0x0A0A0A)

    /// How much of the ink the ground takes, light and dark.
    static let groundMix: (light: CGFloat, dark: CGFloat) = (0.16, 0.20)

    /// The sidebar's background for a light or a dark page.
    func ground(dark: Bool) -> NSColor {
        let base = NSColor(spaceHex: dark ? Self.neutralGround.dark : Self.neutralGround.light)
        guard !isNeutral else { return base }
        return Self.mix(base, ink(dark: dark), dark ? Self.groundMix.dark : Self.groundMix.light)
    }

    /// The color a new space gets: the first one no space of `spaces` has yet (after gray).
    @MainActor static func next(after spaces: [Space]) -> SpaceColor {
        let used = Set(spaces.map(\.color))
        return allCases.dropFirst().first { !used.contains($0) } ?? allCases[1 + spaces.count % (allCases.count - 1)]
    }

    /// A round swatch image (menus).
    func swatch(diameter: CGFloat = 12, dark: Bool) -> NSImage {
        let color = ink(dark: dark)
        return NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
    }

    /// WCAG contrast of two opaque sRGB colors.
    static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            let c = color.usingColorSpace(.sRGB) ?? color
            func channel(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `a` with `fraction` of `b` mixed in, in sRGB.
    static func mix(_ a: NSColor, _ b: NSColor, _ fraction: CGFloat) -> NSColor {
        let x = a.usingColorSpace(.sRGB) ?? a, y = b.usingColorSpace(.sRGB) ?? b
        func m(_ p: CGFloat, _ q: CGFloat) -> CGFloat { p + (q - p) * fraction }
        return NSColor(srgbRed: m(x.redComponent, y.redComponent), green: m(x.greenComponent, y.greenComponent),
                       blue: m(x.blueComponent, y.blueComponent), alpha: 1)
    }

    /// `ink` with its alpha laid over `ground`, as it shows on screen.
    static func composite(_ ink: NSColor, over ground: NSColor) -> NSColor {
        let i = ink.usingColorSpace(.sRGB) ?? ink, g = ground.usingColorSpace(.sRGB) ?? ground
        let a = i.alphaComponent
        return NSColor(srgbRed: i.redComponent * a + g.redComponent * (1 - a), green: i.greenComponent * a + g.greenComponent * (1 - a),
                       blue: i.blueComponent * a + g.blueComponent * (1 - a), alpha: 1)
    }
}

extension NSColor {
    /// sRGB from 0xRRGGBB.
    convenience init(spaceHex hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
