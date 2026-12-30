import AppKit

// The colorful sidebar's color rules, apart from any view.
//
// The render server draws the sidebar: the page's own edge, blurred, then sent through a fixed
// color map (`ArcGlassMap`). The map is the same for the whole height of the sidebar, and it is
// smooth, so it can never draw a band or a line, whatever the page does and however late a
// reading arrives. The docked Vertical sidebar has one map for every page (`live`), so nothing
// ever switches at once: what is read from the page only picks the ink beside each row
// (`ArcGlassRead`).

/// A color as sRGB components, 0 to 1.
struct ArcRGB: Equatable {
    var r: CGFloat, g: CGFloat, b: CGFloat

    init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) { self.r = r; self.g = g; self.b = b }
    init(gray: CGFloat) { self.init(gray, gray, gray) }
    init?(_ color: NSColor) {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        self.init(c.redComponent, c.greenComponent, c.blueComponent)
    }

    var color: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }

    static func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    static func encoded(_ c: CGFloat) -> CGFloat {
        let c = min(1, max(0, c))
        return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    /// WCAG relative luminance.
    var luminance: CGFloat { 0.2126 * Self.linear(r) + 0.7152 * Self.linear(g) + 0.0722 * Self.linear(b) }
    /// The gray as bright as this color, as an sRGB component: evenly spaced to the eye.
    var level: CGFloat { Self.encoded(luminance) }
    /// A light page color as "Force dark mode" paints it (website-dark.css; Chromium's comes close): the lightness
    /// turned around, the hue kept. Dark ones stay as the site made them.
    var forcedDark: ArcRGB {
        guard level > 0.5 else { return self }
        let turn = max(r, g, b) + min(r, g, b)
        func dark(_ c: CGFloat) -> CGFloat { 0.08 + 0.84 * min(1, 1.12 * (1 - turn + c)) }
        return ArcRGB(dark(r), dark(g), dark(b))
    }

    func near(_ other: ArcRGB, _ limit: CGFloat = 0.01) -> Bool {
        abs(r - other.r) < limit && abs(g - other.g) < limit && abs(b - other.b) < limit
    }
    static func average(_ colors: [ArcRGB]) -> ArcRGB {
        guard !colors.isEmpty else { return ArcRGB(gray: 0) }
        let n = CGFloat(colors.count)
        return ArcRGB(colors.reduce(0) { $0 + $1.r } / n, colors.reduce(0) { $0 + $1.g } / n, colors.reduce(0) { $0 + $1.b } / n)
    }
}

/// What happens to a blurred page color before the labels sit on it. Colors the ink already
/// reads on stay the page's own; the others ease toward black or white, keeping their hue.
enum ArcGlassMap: String, CaseIterable {
    /// Light ink: nothing is brighter than `darkCeiling`.
    case dark
    /// Dark ink: nothing is darker than `lightFloor`.
    case light
    /// The docked sidebar: dark stays dark and light stays light, each row has its ink.
    case live

    static let darkCeiling: CGFloat = 0.32
    static let lightFloor: CGFloat = 0.62
    /// Where the ink changes sides: black and white read equally well there.
    static let middle: CGFloat = 0.46

    /// `x` up to `knee`, then easing toward `cap` with no corner.
    private static func ease(_ x: CGFloat, knee: CGFloat, cap: CGFloat) -> CGFloat {
        x <= knee ? x : knee + (cap - knee) * (1 - exp(-(x - knee) / (cap - knee)))
    }

    /// The ends keep their place, the grays around `middle` move apart: little of a page is left
    /// where neither ink reads well.
    private static func spread(_ x: CGFloat) -> CGFloat {
        // x - a·bend: the bend is 0, with no slope, at both ends of the range and 0 in its middle.
        let low = middle - 0.3
        guard x > low, x < low + 0.6 else { return x }
        let u = (x - low) / 0.6
        let bend = sin(2 * .pi * u) * sin(.pi * u) * sin(.pi * u)
        return x - 0.12 * bend
    }

    func level(_ level: CGFloat) -> CGFloat {
        switch self {
        case .dark: Self.ease(level, knee: 0.16, cap: Self.darkCeiling)
        case .light: 1 - Self.ease(1 - level, knee: 0.18, cap: 1 - Self.lightFloor)
        case .live: Self.spread(level)
        }
    }

    func callAsFunction(_ c: ArcRGB) -> ArcRGB {
        mapped(c, r: ArcRGB.linear(c.r), g: ArcRGB.linear(c.g), b: ArcRGB.linear(c.b))
    }

    /// `c`'s color, given its linear components too.
    private func mapped(_ c: ArcRGB, r: CGFloat, g: CGFloat, b: CGFloat) -> ArcRGB {
        let from = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let before = ArcRGB.encoded(from), after = level(before)
        guard abs(after - before) > 0.0001 else { return c }
        let to = ArcRGB.linear(after)
        if to < from {
            let k = to / from
            return ArcRGB(ArcRGB.encoded(r * k), ArcRGB.encoded(g * k), ArcRGB.encoded(b * k))
        }
        let k = (1 - to) / (1 - from)
        return ArcRGB(ArcRGB.encoded(1 - (1 - r) * k), ArcRGB.encoded(1 - (1 - g) * k), ArcRGB.encoded(1 - (1 - b) * k))
    }

    // MARK: For the render server

    private static let side = 32
    /// 32³ colors, 16 bits a channel, blue slices under each other. Made when the map is first used, or by `warm`.
    private var table: Data {
        switch self {
        case .dark: Self.darkTable
        case .light: Self.lightTable
        case .live: Self.liveTable
        }
    }
    private static let darkTable = makeTable(.dark), lightTable = makeTable(.light), liveTable = makeTable(.live)

    private static func makeTable(_ map: ArcGlassMap) -> Data {
        let levels = (0..<side).map { CGFloat($0) * (1 / CGFloat(side - 1)) }, linear = levels.map(ArcRGB.linear)
        var pixels = [UInt16](repeating: .max, count: side * side * side * 4)
        for b in 0..<side { for g in 0..<side { for r in 0..<side {
            let c = map.mapped(ArcRGB(levels[r], levels[g], levels[b]), r: linear[r], g: linear[g], b: linear[b])
            let i = ((b * side + g) * side + r) * 4
            pixels[i] = UInt16((c.r * 65535).rounded())
            pixels[i + 1] = UInt16((c.g * 65535).rounded())
            pixels[i + 2] = UInt16((c.b * 65535).rounded())
        } } }
        return pixels.withUnsafeBytes { Data($0) }
    }

    /// The tables on other cores, ahead of the first page (LaunchWarmup).
    static func warm() {
        for map in allCases { DispatchQueue.global(qos: .userInitiated).async { _ = map.table } }
    }

    /// The map as Core Animation's `lut` filter takes it, in the window's color space (the
    /// filter reads and writes the window's own components).
    func image(in space: CGColorSpace?) -> CGImage? {
        guard let provider = CGDataProvider(data: table as CFData),
              let space = space ?? CGColorSpace(name: CGColorSpace.sRGB), space.model == .rgb else { return nil }
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        return CGImage(width: Self.side, height: Self.side * Self.side, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: Self.side * 8, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Which map the sidebar uses and which ink each part of it takes.
struct ArcGlassRead: Equatable {
    var map: ArcGlassMap
    /// The side most of the page is on: the ink of everything that is not beside one row
    /// (the floating sidebar, the ⌘T bar).
    var isDark: Bool
    /// `live` only: light ink (true) or dark ink, top to bottom of the page. Otherwise empty.
    var darkRows: [Bool] = []

    static let rowCount = 72

    static func uniform(dark: Bool) -> ArcGlassRead { ArcGlassRead(map: dark ? .dark : .light, isDark: dark) }

    /// `rows` is the page's edge, top to bottom, as blurred as on screen. `previous` is what
    /// shows now: a close call stays with it, so the ink does not flicker back and forth.
    /// `splits`: false where one ink serves the whole edge (the Horizontal layout's bars).
    static func make(_ rows: [ArcRGB], previous: ArcGlassRead? = nil, splits: Bool = true) -> ArcGlassRead {
        let levels = rows.map(\.level)
        guard !levels.isEmpty else { return previous ?? .uniform(dark: false) }
        let count = CGFloat(levels.count)
        // How far each map would move the page's colors.
        let darkCost = levels.reduce(0) { $0 + abs(ArcGlassMap.dark.level($1) - $1) } / count
        let lightCost = levels.reduce(0) { $0 + abs(ArcGlassMap.light.level($1) - $1) } / count
        var lean = lightCost - darkCost
        if let previous { lean += previous.isDark ? 0.03 : -0.03 }
        let isDark = lean > 0

        guard splits else { return .uniform(dark: isDark) }

        // Each row for itself: a boundary that scrolls by changes the rows it passes, one after the other.
        let old = previous?.map == .live && previous?.darkRows.count == levels.count ? previous?.darkRows : nil
        let darkRows = levels.indices.map { i -> Bool in
            let edge = ArcGlassMap.middle + (old.map { $0[i] ? 0.03 : -0.03 } ?? 0)
            return levels[i] < edge
        }
        return ArcGlassRead(map: .live, isDark: isDark, darkRows: darkRows)
    }

    /// The edge after the blur the render server gives it: `sigma` in rows; past the ends
    /// there is nothing, so the rows within count more.
    static func blurred(_ rows: [ArcRGB], sigma: CGFloat) -> [ArcRGB] {
        guard rows.count > 1, sigma > 0.05 else { return rows }
        let reach = min(rows.count, Int((sigma * 3).rounded(.up)))
        let weights = (-reach...reach).map { exp(-CGFloat($0 * $0) / (2 * sigma * sigma)) }
        return rows.indices.map { i in
            var sum = ArcRGB(gray: 0), total: CGFloat = 0
            for (n, weight) in weights.enumerated() where rows.indices.contains(i + n - reach) {
                let c = rows[i + n - reach]
                total += weight
                sum.r += c.r * weight; sum.g += c.g * weight; sum.b += c.b * weight
            }
            return ArcRGB(sum.r / total, sum.g / total, sum.b / total)
        }
    }
}
