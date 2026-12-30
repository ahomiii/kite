import AppKit

// Ardia's group folder icon (ardia-ui `sidebar/group_list/folder_art.rs`, Apache-2.0), drawn with
// Core Animation: a rear panel with a tab (a top-to-bottom gradient of the folder's inside) and a
// front face, both outlined. Open, the front tilts forward and the rear leans back; a collapsed group
// that still shows its selected tab is ajar (30 % open). The colors come from the group tint in
// OKLab: an outline that keeps 3.3:1 against the sidebar, a pale (light) or deep (dark) face.

/// The four colors of a folder icon.
struct ArcFolderPalette: Equatable {
    var stroke: NSColor
    var face: NSColor
    var insideTop: NSColor
    var insideBottom: NSColor

    private typealias RGB = (Double, Double, Double)

    private struct InkSide {
        var outlineStart, outlineEnd, outlineChroma, pastelChroma, pastelChromaMax: Double
        var face, faceChroma, faceChromaMax, insideTop, insideBottom: Double
    }

    private static let light = InkSide(outlineStart: 0.62, outlineEnd: 0.2, outlineChroma: 1, pastelChroma: 2, pastelChromaMax: 0.1,
                                       face: 0.94, faceChroma: 0.6, faceChromaMax: 0.05, insideTop: 0.3, insideBottom: 0.55)
    private static let dark = InkSide(outlineStart: 0.8, outlineEnd: 0.98, outlineChroma: 0.75, pastelChroma: 0, pastelChromaMax: 0,
                                      face: 0.32, faceChroma: 0.5, faceChromaMax: 0.05, insideTop: 0.45, insideBottom: 0.2)
    static let outlineContrast = 3.3
    private static let step = 0.01

    /// Ardia's `folder_palette` for a group tint (nil: the neutral greys) on `backdrop`.
    static func make(tint hex: UInt32?, dark: Bool, backdrop: NSColor) -> ArcFolderPalette {
        guard let hex else { return neutral(dark: dark) }
        let tintRGB = rgb(hex)
        let backdrops = [rgb(backdrop)]
        let tint = lch(tintRGB)
        let outline = legibleOutline(tintRGB, dark: dark, backdrops: backdrops)
        let side = outline.dark ? Self.dark : Self.light
        let face = lchRGB(l: side.face, c: min(tint.c * side.faceChroma, side.faceChromaMax), h: tint.h)
        return ArcFolderPalette(stroke: color(outline.stroke), face: color(face),
                                insideTop: color(mix(face, outline.stroke, side.insideTop)),
                                insideBottom: color(mix(face, outline.stroke, side.insideBottom)))
    }

    private static func neutral(dark: Bool) -> ArcFolderPalette {
        let white: RGB = (1, 1, 1)
        if dark {
            let faceDark = rgb(0x211E29), insideDark = rgb(0x15121E)
            return ArcFolderPalette(stroke: color(mix(white, white, 0.64)), face: color(mix(faceDark, white, 0.12)),
                                    insideTop: color(mix(faceDark, white, 0.4)), insideBottom: color(mix(insideDark, white, 0.24)))
        }
        let tint = rgb(0x6E6E73)
        return ArcFolderPalette(stroke: color(tint), face: color(mix(white, tint, 0.06)),
                                insideTop: color(mix(white, tint, 0.34)), insideBottom: color(mix(white, tint, 0.64)))
    }

    // MARK: Color math (sRGB ↔ OKLab, WCAG contrast)

    private static func quantize(_ c: RGB) -> RGB {
        func q(_ v: Double) -> Double { (min(max(v, 0), 1) * 255).rounded() / 255 }
        return (q(c.0), q(c.1), q(c.2))
    }

    private static func rgb(_ hex: UInt32) -> RGB {
        (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }

    private static func rgb(_ color: NSColor) -> RGB {
        let c = color.usingColorSpace(.sRGB) ?? .black
        return quantize((Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)))
    }

    private static func color(_ c: RGB) -> NSColor {
        let q = quantize(c)
        return NSColor(srgbRed: q.0, green: q.1, blue: q.2, alpha: 1)
    }

    private static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        quantize((a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t))
    }

    private static func luminance(_ c: RGB) -> Double {
        func ch(_ s: Double) -> Double { s <= 0.039_28 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
        return 0.2126 * ch(c.0) + 0.7152 * ch(c.1) + 0.0722 * ch(c.2)
    }

    private static func contrast(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private static func toLinear(_ s: Double) -> Double { s <= 0.040_45 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
    private static func toGamma(_ l: Double) -> Double { l <= 0.003_130_8 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055 }

    private static func oklab(_ c: RGB) -> (Double, Double, Double) {
        let r = toLinear(c.0), g = toLinear(c.1), b = toLinear(c.2)
        let l = cbrt(0.412_221_470_8 * r + 0.536_332_536_3 * g + 0.051_445_992_9 * b)
        let m = cbrt(0.211_903_498_2 * r + 0.680_699_545_1 * g + 0.107_396_956_6 * b)
        let s = cbrt(0.088_302_461_9 * r + 0.281_718_837_6 * g + 0.629_978_700_5 * b)
        return (0.210_454_255_3 * l + 0.793_617_785 * m - 0.004_072_046_8 * s,
                1.977_998_495_1 * l - 2.428_592_205 * m + 0.450_593_709_9 * s,
                0.025_904_037_1 * l + 0.782_771_766_2 * m - 0.808_675_766 * s)
    }

    private static func fromOklab(_ lab: (Double, Double, Double)) -> RGB {
        let l = pow(lab.0 + 0.396_337_777_4 * lab.1 + 0.215_803_757_3 * lab.2, 3)
        let m = pow(lab.0 - 0.105_561_345_8 * lab.1 - 0.063_854_172_8 * lab.2, 3)
        let s = pow(lab.0 - 0.089_484_177_5 * lab.1 - 1.291_485_548 * lab.2, 3)
        return (toGamma(4.076_741_662_1 * l - 3.307_711_591_3 * m + 0.230_969_929_2 * s),
                toGamma(-1.268_438_004_6 * l + 2.609_757_401_1 * m - 0.341_319_396_5 * s),
                toGamma(-0.004_196_086_3 * l - 0.703_418_614_7 * m + 1.707_614_701 * s))
    }

    private static func lch(_ c: RGB) -> (l: Double, c: Double, h: Double) {
        let lab = oklab(c)
        return (lab.0, hypot(lab.1, lab.2), atan2(lab.2, lab.1))
    }

    private static func inGamut(_ c: RGB) -> Bool {
        [c.0, c.1, c.2].allSatisfy { $0 >= -1e-4 && $0 <= 1 + 1e-4 }
    }

    /// The color at lightness `l`, hue `h` and the most chroma up to `c` that stays in sRGB.
    private static func lchRGB(l: Double, c: Double, h: Double) -> RGB {
        func at(_ chroma: Double) -> RGB { fromOklab((l, chroma * cos(h), chroma * sin(h))) }
        var low = 0.0, high = c
        if inGamut(at(c)) {
            low = c
        } else {
            for _ in 0..<16 {
                let mid = (low + high) / 2
                if inGamut(at(mid)) { low = mid } else { high = mid }
            }
        }
        return quantize(at(low))
    }

    private static func worstContrast(_ c: RGB, _ backdrops: [RGB]) -> Double {
        backdrops.map { contrast(c, $0) }.min() ?? .infinity
    }

    private struct Outline { var dark: Bool; var stroke: RGB; var contrast: Double }

    private static func outlineChroma(_ tint: (l: Double, c: Double, h: Double), _ side: InkSide) -> Double {
        max(tint.c * side.outlineChroma, min(tint.c * side.pastelChroma, side.pastelChromaMax))
    }

    private static func outlineStart(_ tint: (l: Double, c: Double, h: Double), dark: Bool) -> Double {
        dark ? max(tint.l, Self.dark.outlineStart) : min(tint.l, Self.light.outlineStart)
    }

    private static func folderOutline(_ tintRGB: RGB, dark: Bool, backdrops: [RGB]) -> Outline {
        let side = dark ? Self.dark : Self.light
        let tint = lch(tintRGB)
        let c = outlineChroma(tint, side)
        let start = outlineStart(tint, dark: dark)
        var l = start
        var stroke = start == tint.l ? tintRGB : lchRGB(l: l, c: c, h: tint.h)
        var contrast = backdrops.isEmpty ? .infinity : worstContrast(stroke, backdrops)
        while contrast < outlineContrast && (dark ? l < side.outlineEnd : l > side.outlineEnd) {
            l += dark ? step : -step
            stroke = lchRGB(l: l, c: c, h: tint.h)
            contrast = worstContrast(stroke, backdrops)
        }
        return Outline(dark: dark, stroke: stroke, contrast: contrast)
    }

    private static func faceIsDark(_ l: Double) -> Bool { l >= (Self.light.outlineStart + Self.dark.outlineStart) / 2 }

    private static func nearestLegibleOutline(_ tintRGB: RGB, dark: Bool, backdrops: [RGB]) -> Outline? {
        let tint = lch(tintRGB)
        let start = outlineStart(tint, dark: dark)
        let c = outlineChroma(tint, dark ? Self.dark : Self.light)
        var k = 1.0
        while k * step <= 1 {
            for l in [start - k * step, start + k * step] where (0...1).contains(l) {
                let stroke = lchRGB(l: l, c: c, h: tint.h)
                let found = worstContrast(stroke, backdrops)
                if found >= outlineContrast { return Outline(dark: faceIsDark(l), stroke: stroke, contrast: found) }
            }
            k += 1
        }
        let greys = (0...255).map { v -> (RGB, Double) in
            let g = Double(v) / 255
            return ((g, g, g), lch((g, g, g)).l)
        }.sorted { abs($0.1 - start) < abs($1.1 - start) }
        for (grey, l) in greys {
            let found = worstContrast(grey, backdrops)
            if found >= outlineContrast { return Outline(dark: faceIsDark(l), stroke: grey, contrast: found) }
        }
        return nil
    }

    private static func legibleOutline(_ tint: RGB, dark: Bool, backdrops: [RGB]) -> Outline {
        let preferred = folderOutline(tint, dark: dark, backdrops: backdrops)
        if preferred.contrast >= outlineContrast { return preferred }
        let opposite = folderOutline(tint, dark: !dark, backdrops: backdrops)
        if opposite.contrast >= outlineContrast { return opposite }
        if let nearest = nearestLegibleOutline(tint, dark: dark, backdrops: backdrops) { return nearest }
        return opposite.contrast > preferred.contrast ? opposite : preferred
    }
}

/// The folder icon layer (a square, `side` pt). `openness` 0 = closed, 1 = open, 0.3 = ajar; changes
/// morph over Ardia's 200 ms (scaled by the distance, smoothstep).
final class ArcFolderIconLayer: CALayer {
    private let rearFill = CAGradientLayer()
    private let rearMask = CAShapeLayer()
    private let rearStroke = CAShapeLayer()
    private let frontFill = CAShapeLayer()
    private let frontStroke = CAShapeLayer()
    private(set) var openness: CGFloat = 0
    var palette: ArcFolderPalette? { didSet { if palette != oldValue { applyColors() } } }

    static let ajar: CGFloat = 0.3
    static let openDuration: TimeInterval = 0.2

    private static let rearClosed: [CGPoint] = [(26, 88), (26, 21), (30, 18), (54, 18), (66, 26), (92, 26), (96, 30), (96, 88)].map(CGPoint.init)
    private static let rearOpen: [CGPoint] = [(31, 88), (15, 31), (19, 28), (37, 28), (47, 34), (67, 34), (71, 38), (91, 88)].map(CGPoint.init)
    private static let frontClosed: [CGPoint] = [(26, 36), (96, 36), (96, 88), (26, 88)].map(CGPoint.init)
    private static let frontOpen: [CGPoint] = [(48.61, 43), (106.65, 43), (91, 88), (31, 88)].map(CGPoint.init)
    private static let rearRadius: CGFloat = 8, frontRadius: CGFloat = 9, strokeWidth: CGFloat = 8
    private static let center = CGPoint(x: 61, y: 53)
    private static let unitsPerSide: CGFloat = 81

    override init() {
        super.init()
        setup()
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        rearFill.mask = rearMask
        for stroke in [rearStroke, frontStroke] {
            stroke.fillColor = nil
            stroke.lineJoin = .round
        }
        for layer in [rearFill, rearStroke, frontFill, frontStroke] as [CALayer] {
            layer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "colors": NSNull(),
                             "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull()]
            addSublayer(layer)
        }
        rearMask.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        CATransaction.arcWithoutAnimation {
            for layer in [rearFill, rearStroke, frontFill, frontStroke] as [CALayer] { layer.frame = bounds }
            rearMask.frame = rearFill.bounds
            let flipped = contentsAreFlipped()
            rearFill.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)   // the top
            rearFill.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
            applyPaths(openness)
        }
    }

    private func applyColors() {
        guard let palette else { return }
        CATransaction.arcWithoutAnimation {
            rearFill.colors = [palette.insideTop.cgColor, palette.insideBottom.cgColor]
            rearStroke.strokeColor = palette.stroke.cgColor
            frontStroke.strokeColor = palette.stroke.cgColor
            frontFill.fillColor = palette.face.cgColor
        }
    }

    private func paths(_ progress: CGFloat) -> (rear: CGPath, front: CGPath) {
        let u = progress * progress * (3 - 2 * progress)   // smoothstep
        func blend(_ a: [CGPoint], _ b: [CGPoint]) -> [CGPoint] {
            zip(a, b).map { CGPoint(x: $0.x + ($1.x - $0.x) * u, y: $0.y + ($1.y - $0.y) * u) }
        }
        let side = min(bounds.width, bounds.height)
        let unit = side / Self.unitsPerSide
        let mid = CGPoint(x: bounds.midX, y: bounds.midY)
        // Ardia's y grows downward; this layer's does only when it renders flipped (in a flipped view).
        let down: CGFloat = contentsAreFlipped() ? 1 : -1
        let map = { (p: CGPoint) in CGPoint(x: mid.x + (p.x - Self.center.x) * unit, y: mid.y + down * (p.y - Self.center.y) * unit) }
        return (Self.rounded(blend(Self.rearClosed, Self.rearOpen), radius: Self.rearRadius, map: map),
                Self.rounded(blend(Self.frontClosed, Self.frontOpen), radius: Self.frontRadius, map: map))
    }

    private func applyPaths(_ progress: CGFloat) {
        let (rear, front) = paths(progress)
        let width = Self.strokeWidth * min(bounds.width, bounds.height) / Self.unitsPerSide
        rearMask.path = rear
        rearStroke.path = rear
        frontFill.path = front
        frontStroke.path = front
        rearStroke.lineWidth = width
        frontStroke.lineWidth = width
    }

    /// Ardia's `rounded_path`: each corner cut by up to `radius` (at most a third of each side) and
    /// joined by a quadratic curve through the corner.
    private static func rounded(_ points: [CGPoint], radius: CGFloat, map: (CGPoint) -> CGPoint) -> CGPath {
        let path = CGMutablePath()
        let n = points.count
        for (i, v) in points.enumerated() {
            let prev = points[(i + n - 1) % n], next = points[(i + 1) % n]
            let d1 = hypot(prev.x - v.x, prev.y - v.y), d2 = hypot(next.x - v.x, next.y - v.y)
            guard d1 > 0, d2 > 0 else { continue }
            let a = min(radius, d1 / 3) / d1, b = min(radius, d2 / 3) / d2
            let before = CGPoint(x: v.x + (prev.x - v.x) * a, y: v.y + (prev.y - v.y) * a)
            let after = CGPoint(x: v.x + (next.x - v.x) * b, y: v.y + (next.y - v.y) * b)
            if i == 0 { path.move(to: map(before)) } else { path.addLine(to: map(before)) }
            path.addQuadCurve(to: map(after), control: map(v))
        }
        path.closeSubpath()
        return path
    }

    /// Opens, closes or sets the folder ajar; animated unless `animated` is false or Reduce Motion is on.
    @MainActor func setOpenness(_ target: CGFloat, animated: Bool) {
        guard target != openness else { return }
        let from = openness
        openness = target
        guard animated, !Motion.reduceMotion, bounds.width > 0 else {
            CATransaction.arcWithoutAnimation { applyPaths(target) }
            return
        }
        // Keyframes along Ardia's morph (the points blend with smoothstep, so the path isn't a
        // straight interpolation of the two ends).
        let steps = 12
        let values = (0...steps).map { CGFloat($0) / CGFloat(steps) }.map { from + (target - from) * $0 }
        let shapes = values.map(paths)
        let duration = Motion.scaled(Self.openDuration * Double(abs(target - from)))
        func animate(_ layer: CAShapeLayer, _ pick: ((rear: CGPath, front: CGPath)) -> CGPath) {
            let anim = CAKeyframeAnimation(keyPath: "path")
            anim.values = shapes.map(pick)
            anim.duration = duration
            anim.calculationMode = .linear
            layer.add(anim, forKey: "open")
        }
        CATransaction.arcWithoutAnimation { applyPaths(target) }
        animate(rearMask, \.rear)
        animate(rearStroke, \.rear)
        animate(frontFill, \.front)
        animate(frontStroke, \.front)
    }
}

private extension CGPoint {
    init(_ p: (CGFloat, CGFloat)) { self.init(x: p.0, y: p.1) }
}
