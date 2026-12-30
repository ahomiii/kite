import AppKit

/// Metrics of the Chromium-style chrome Brave draws (`BraveChrome` and its
/// views), collected in one place.
struct ChromiumStyle: Equatable {
    static let brave = ChromiumStyle()

    // MARK: Metrics

    /// Toolbar row.
    var toolbarHeight: CGFloat { 40 }
    var omniboxRadius: CGFloat { 8 }
    /// Unnamed group chip: an empty 32 pt square (measured 31.5).
    var unnamedChipSize: CGFloat { 32 }
    /// Group underline: 2 pt at the strip's bottom (y 38–40, measured).
    var groupLineInset: CGFloat { 2 }

    /// Accessibility label of the app menu button.
    var appMenuLabel: String { "Customize and control \(AppInfo.name)" }
}

/// The Kite mark (docs/logo/kite-mark.svg) as vector paths: the monochrome
/// mark for internal pages, and the Shields glyph (a shield with the mark).
@MainActor
enum KiteMark {
    /// The mark in a 24-unit box, y down. The spars are cut out of the body
    /// (slightly wider than in the SVG so they survive at 16 pt).
    static let unitPath: CGPath = {
        let s: CGFloat = 24.0 / 680, ox: CGFloat = 192, oy: CGFloat = 207
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x - ox) * s, y: (y - oy) * s) }
        let body = CGMutablePath()
        body.addLines(between: [p(490.4, 229.1), p(722.2, 348.6), p(609.9, 708.4), p(341.8, 443.4)])
        body.closeSubpath()
        let spars = CGMutablePath()
        spars.move(to: p(490.4, 229.1)); spars.addLine(to: p(609.9, 708.4))
        spars.move(to: p(341.8, 443.4)); spars.addLine(to: p(722.2, 348.6))
        let cut = spars.copy(strokingWithWidth: 30 * s, lineCap: .butt, lineJoin: .miter, miterLimit: 4)
        var transform = CGAffineTransform(scaleX: s, y: s).translatedBy(x: -ox, y: -oy)
        let tail = SVGPath.parse("M592 678C581 820 548 813 390.6 855.6L393.4 864.4C556 826 598 821 613 680Z")
            .copy(using: &transform) ?? CGMutablePath()
        return body.subtracting(cut).union(tail)
    }()

    /// A heater shield in `rect` (y down).
    static func shield(in rect: CGRect) -> CGPath {
        let w = rect.width, h = rect.height, x = rect.minX, y = rect.minY
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x + w / 2, y: y))
        path.addCurve(to: CGPoint(x: x + w, y: y + h * 0.16),
                      control1: CGPoint(x: x + w * 0.68, y: y + h * 0.08), control2: CGPoint(x: x + w * 0.86, y: y + h * 0.12))
        path.addLine(to: CGPoint(x: x + w, y: y + h * 0.46))
        path.addCurve(to: CGPoint(x: x + w / 2, y: y + h),
                      control1: CGPoint(x: x + w, y: y + h * 0.74), control2: CGPoint(x: x + w * 0.78, y: y + h * 0.9))
        path.addCurve(to: CGPoint(x: x, y: y + h * 0.46),
                      control1: CGPoint(x: x + w * 0.22, y: y + h * 0.9), control2: CGPoint(x: x, y: y + h * 0.74))
        path.addLine(to: CGPoint(x: x, y: y + h * 0.16))
        path.addCurve(to: CGPoint(x: x + w / 2, y: y),
                      control1: CGPoint(x: x + w * 0.14, y: y + h * 0.12), control2: CGPoint(x: x + w * 0.32, y: y + h * 0.08))
        path.closeSubpath()
        return path
    }

    /// Kite's brand gradient (sky → indigo, from the app icon's facets).
    static let gradient = [NSColor(kiteHex: 0x52B4FF), NSColor(kiteHex: 0x2C74F2), NSColor(kiteHex: 0x3828B8)]
}
