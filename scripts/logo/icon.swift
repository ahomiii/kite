// Kite logo / icon generator. Headless (CoreGraphics + ImageIO only), one geometry for everything:
// PNG previews, the SVG logos, the Icon Composer bundle (.icon), the legacy .iconset and the DMG art.
//
// Normally run through scripts/logo/generate.sh, which regenerates every committed asset.
// Commands (compile with swiftc first):
//   compare <out.png>                 side-by-side sheet of the refinements (16/32/128/512, light + dark)
//   png <variant> <light|dark> <px> <out.png>   one framed icon (Apple macOS grid, with margins)
//   svg <repo-root>                   docs/logo/kite-logo{,-dark}.svg, kite-mark.svg, Resources/Pages/kite-logo.svg
//   iconset <dir>                     legacy AppIcon.iconset PNGs (pre-macOS 26 fallback, small sizes hinted)
//   icon <AppIcon.icon dir>           Icon Composer bundle (layers + icon.json: light, dark, tinted/clear)
//   dmg <dir>                         DMG window background (background.png + background@2x.png)
//   sheet <out.png> <png>…            labelled row of renders (used for docs/logo/appearances.png)
//
// The concepts this grew out of (Facet / Swoosh / Glass / Origami) are in docs/logo/concepts.png;
// their code is in git history (commit 127397a). Refinements A/B/C are compared in
// docs/logo/refinements.png; A ("Balanced") shipped as FINAL.
import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

// MARK: - colour, paint, path

struct RGBA {
    var r, g, b, a: CGFloat
    init(_ hex: UInt32, _ a: CGFloat = 1) {
        r = CGFloat((hex >> 16) & 0xff) / 255; g = CGFloat((hex >> 8) & 0xff) / 255; b = CGFloat(hex & 0xff) / 255
        self.a = a
    }
    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var hex: String { String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
    var json: String { String(format: "extended-srgb:%.5f,%.5f,%.5f,%.5f", r, g, b, a) }
    func alpha(_ x: CGFloat) -> RGBA { var c = self; c.a = x; return c }
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func f(_ v: CGFloat) -> String {
    let s = String(format: "%.1f", v)
    return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
}

enum Paint {
    case solid(RGBA)
    case linear([(CGFloat, RGBA)], CGPoint, CGPoint)
    case radial([(CGFloat, RGBA)], CGPoint, CGFloat)

    func applying(_ t: CGAffineTransform) -> Paint {
        switch self {
        case .solid: return self
        case let .linear(s, a, b): return .linear(s, a.applying(t), b.applying(t))
        case let .radial(s, c, r): return .radial(s, c.applying(t), r * t.a)
        }
    }
}

struct VPath {
    enum Op { case m(CGPoint), l(CGPoint), c(CGPoint, CGPoint, CGPoint), z }
    var ops: [Op] = []
    mutating func move(_ p: CGPoint) { ops.append(.m(p)) }
    mutating func line(_ p: CGPoint) { ops.append(.l(p)) }
    mutating func curve(_ c1: CGPoint, _ c2: CGPoint, _ p: CGPoint) { ops.append(.c(c1, c2, p)) }
    mutating func close() { ops.append(.z) }
    static func poly(_ p: [CGPoint]) -> VPath {
        var v = VPath(); v.move(p[0]); for q in p.dropFirst() { v.line(q) }; v.close(); return v
    }
    func applying(_ t: CGAffineTransform) -> VPath {
        VPath(ops: ops.map {
            switch $0 {
            case let .m(p): return .m(p.applying(t))
            case let .l(p): return .l(p.applying(t))
            case let .c(a, b, p): return .c(a.applying(t), b.applying(t), p.applying(t))
            case .z: return .z
            }
        })
    }
    var cg: CGPath {
        let p = CGMutablePath()
        for o in ops {
            switch o {
            case let .m(q): p.move(to: q)
            case let .l(q): p.addLine(to: q)
            case let .c(a, b, q): p.addCurve(to: q, control1: a, control2: b)
            case .z: p.closeSubpath()
            }
        }
        return p
    }
    var svg: String {
        ops.map {
            switch $0 {
            case let .m(q): return "M\(f(q.x)) \(f(q.y))"
            case let .l(q): return "L\(f(q.x)) \(f(q.y))"
            case let .c(a, b, q): return "C\(f(a.x)) \(f(a.y)) \(f(b.x)) \(f(b.y)) \(f(q.x)) \(f(q.y))"
            case .z: return "Z"
            }
        }.joined()
    }
}

struct Shadow { var dx: CGFloat, dy: CGFloat, sigma: CGFloat, color: RGBA }

struct Shape { var name: String; var path: VPath; var paint: Paint }

/// Shapes composited together (one shadow for the whole group, like a sheet of paper).
struct Group {
    var name: String
    var shadow: Shadow? = nil
    var shapes: [Shape]
    func applying(_ t: CGAffineTransform) -> Group {
        var g = self
        g.shapes = shapes.map { Shape(name: $0.name, path: $0.path.applying(t), paint: $0.paint.applying(t)) }
        if let s = shadow { g.shadow = Shadow(dx: s.dx * t.a, dy: s.dy * t.a, sigma: s.sigma * t.a, color: s.color) }
        return g
    }
}

// MARK: - geometry helpers

func rot(_ p: CGPoint, _ c: CGPoint, _ deg: CGFloat) -> CGPoint {
    let a = deg * .pi / 180, dx = p.x - c.x, dy = p.y - c.y
    return pt(c.x + dx * cos(a) - dy * sin(a), c.y + dx * sin(a) + dy * cos(a))
}
func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { pt(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t) }
func along(_ from: CGPoint, _ to: CGPoint, _ d: CGFloat) -> CGPoint {
    let l = hypot(to.x - from.x, to.y - from.y); return lerp(from, to, d / l)
}
func normal(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
    let l = hypot(b.x - a.x, b.y - a.y); return pt(-(b.y - a.y) / l, (b.x - a.x) / l)
}
func intersect(_ p: CGPoint, _ d: CGPoint, _ q: CGPoint, _ e: CGPoint) -> CGPoint {
    let den = d.x * e.y - d.y * e.x
    if abs(den) < 1e-6 { return lerp(p, q, 0.5) }
    let t = ((q.x - p.x) * e.y - (q.y - p.y) * e.x) / den
    return pt(p.x + d.x * t, p.y + d.y * t)
}

/// Continuous-corner ("squircle") rounded rect: one G2-blended cubic per corner, extent 1.528 r.
func squircle(_ r: CGRect, radius: CGFloat) -> VPath {
    let L = min(1.528 * radius, min(r.width, r.height) / 2), c = 0.822 * L
    let (x0, y0, x1, y1) = (r.minX, r.minY, r.maxX, r.maxY)
    var p = VPath()
    p.move(pt(x0 + L, y0)); p.line(pt(x1 - L, y0))
    p.curve(pt(x1 - L + c, y0), pt(x1, y0 + L - c), pt(x1, y0 + L)); p.line(pt(x1, y1 - L))
    p.curve(pt(x1, y1 - L + c), pt(x1 - L + c, y1), pt(x1 - L, y1)); p.line(pt(x0 + L, y1))
    p.curve(pt(x0 + L - c, y1), pt(x0, y1 - L + c), pt(x0, y1 - L)); p.line(pt(x0, y0 + L))
    p.curve(pt(x0, y0 + L - c), pt(x0 + L - c, y0), pt(x0 + L, y0)); p.close()
    return p
}

/// Catmull-Rom spline through `p` as cubic Béziers (continuing an open path).
func smooth(_ v: inout VPath, _ p: [CGPoint]) {
    for i in 0..<(p.count - 1) {
        let a = p[max(i - 1, 0)], b = p[i], c = p[i + 1], d = p[min(i + 2, p.count - 1)]
        v.curve(pt(b.x + (c.x - a.x) / 6, b.y + (c.y - a.y) / 6), pt(c.x - (d.x - b.x) / 6, c.y - (d.y - b.y) / 6), c)
    }
}

/// Tapered ribbon along a cubic with a round tip. Width runs w0 → peak (at 30 %) → w1, so the tail
/// can start narrow inside the kite's tip and nothing pokes out sideways (matters for glass layers).
func ribbon(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, w0: CGFloat, w1: CGFloat, peak: CGFloat? = nil) -> VPath {
    let wp = peak ?? w0
    func width(_ t: CGFloat) -> CGFloat {
        t < 0.3 ? w0 + (wp - w0) * sin(t / 0.3 * .pi / 2) : wp + (w1 - wp) * (t - 0.3) / 0.7
    }
    var L: [CGPoint] = [], R: [CGPoint] = []
    let n = 24
    for i in 0...n {
        let t = CGFloat(i) / CGFloat(n)
        let (p, d) = cubicAt(p0, p1, p2, p3, t)
        let w = width(t) / 2
        L.append(pt(p.x - d.y * w, p.y + d.x * w)); R.append(pt(p.x + d.y * w, p.y - d.x * w))
    }
    var v = VPath()
    v.move(L[0]); smooth(&v, L)
    // round tip: two quarter arcs from L.last around p3 to R.last
    let (_, d) = cubicAt(p0, p1, p2, p3, 1)
    let r = w1 / 2, k: CGFloat = 0.5523, nl = pt(-d.y, d.x)
    let l3 = L[n], r3 = R[n], tip = pt(p3.x + d.x * r, p3.y + d.y * r)
    v.curve(pt(l3.x + d.x * r * k, l3.y + d.y * r * k), pt(tip.x + nl.x * r * k, tip.y + nl.y * r * k), tip)
    v.curve(pt(tip.x - nl.x * r * k, tip.y - nl.y * r * k), pt(r3.x + d.x * r * k, r3.y + d.y * r * k), r3)
    smooth(&v, R.reversed()); v.close()
    return v
}

func cubicAt(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> (CGPoint, CGPoint) {
    let u = 1 - t
    let p = pt(u*u*u*p0.x + 3*u*u*t*p1.x + 3*u*t*t*p2.x + t*t*t*p3.x, u*u*u*p0.y + 3*u*u*t*p1.y + 3*u*t*t*p2.y + t*t*t*p3.y)
    let d = pt(3*u*u*(p1.x-p0.x) + 6*u*t*(p2.x-p1.x) + 3*t*t*(p3.x-p2.x), 3*u*u*(p1.y-p0.y) + 6*u*t*(p2.y-p1.y) + 3*t*t*(p3.y-p2.y))
    let l = hypot(d.x, d.y)
    return (p, pt(d.x / l, d.y / l))
}

// MARK: - the kite

struct Kite {
    var top, right, bottom, left, cross: CGPoint
    init(cx: CGFloat, cy: CGFloat, w: CGFloat, ht: CGFloat, hb: CGFloat, angle: CGFloat) {
        let c = pt(cx, cy); cross = c
        top = rot(pt(cx, cy - ht), c, angle); bottom = rot(pt(cx, cy + hb), c, angle)
        left = rot(pt(cx - w, cy), c, angle); right = rot(pt(cx + w, cy), c, angle)
    }
    var outline: VPath { .poly([top, right, bottom, left]) }
}

struct Palette {
    var plate: (RGBA, RGBA)          // top, bottom of the icon plate
    var tl: (RGBA, RGBA), tr: (RGBA, RGBA), bl: (RGBA, RGBA), br: (RGBA, RGBA)
    var tail: (RGBA, RGBA)
    var crease: CGFloat              // white ridge highlight along the spine (0 = none)
    var shadow: RGBA                 // kite cast shadow
    var rim: CGFloat                 // plate top rim light
}

enum TailStyle { case ribbon, bows }

struct Variant {
    var key: String, name: String, blurb: String
    var cx: CGFloat, cy: CGFloat, w: CGFloat, ht: CGFloat, hb: CGFloat, angle: CGFloat
    var tail: (c1: CGPoint, c2: CGPoint, end: CGPoint, w0: CGFloat, w1: CGFloat)
    var tailStyle: TailStyle
    var light: Palette, dark: Palette
    func palette(_ dark: Bool) -> Palette { dark ? self.dark : light }
    var kite: Kite { Kite(cx: cx, cy: cy, w: w, ht: ht, hb: hb, angle: angle) }
}

// Shared refined palette: lit from the upper left. Left (lit) half sky → blue, right half
// periwinkle → deep indigo; every facet runs light→dark away from the light.
let lightKite = Palette(
    plate: (RGBA(0xFFFFFF), RGBA(0xE8ECF4)),
    tl: (RGBA(0x8FDCFF), RGBA(0x55B9FF)), tr: (RGBA(0x7A78FA), RGBA(0x5B54EC)),
    bl: (RGBA(0x45A2FF), RGBA(0x2569EE)), br: (RGBA(0x4A3BDB), RGBA(0x2F1FA6)),
    tail: (RGBA(0x3A2CC0), RGBA(0x6F95FF)),
    crease: 0.55, shadow: RGBA(0x2A2F8F, 0.26), rim: 0.6)
let darkKite = Palette(
    plate: (RGBA(0x30333F), RGBA(0x15161C)),
    tl: (RGBA(0x9BE2FF), RGBA(0x5DC0FF)), tr: (RGBA(0x8886FF), RGBA(0x645EF4)),
    bl: (RGBA(0x4FAAFF), RGBA(0x2E73F5)), br: (RGBA(0x5344E6), RGBA(0x3524B4)),
    tail: (RGBA(0x5446DA), RGBA(0x86A8FF)),
    crease: 0.45, shadow: RGBA(0x000000, 0.45), rim: 0.14)

// Geometry is in the full-bleed 1024 icon canvas (Icon Composer space: the squircle fills it).
let refinedTail = (c1: pt(604, 862), c2: pt(568, 912), end: pt(384, 906), w0: CGFloat(27), w1: CGFloat(11))

let variants: [Variant] = [
    Variant(key: "A", name: "Balanced", blurb: "re-centred, 1:2 kite, bolder tail, crease light",
            cx: 522, cy: 378, w: 214, ht: 194, hb: 388, angle: -14,
            tail: refinedTail, tailStyle: .ribbon, light: lightKite, dark: darkKite),
    Variant(key: "B", name: "Folded", blurb: "paper bows on a fine string",
            cx: 522, cy: 378, w: 214, ht: 194, hb: 388, angle: -14,
            tail: (c1: pt(604, 862), c2: pt(568, 912), end: pt(384, 906), w0: 12, w1: 8),
            tailStyle: .bows, light: lightKite, dark: darkKite),
    Variant(key: "C", name: "Sky", blurb: "Balanced on a day / night sky plate",
            cx: 522, cy: 378, w: 214, ht: 194, hb: 388, angle: -14,
            tail: refinedTail, tailStyle: .ribbon,
            light: { var p = lightKite; p.plate = (RGBA(0xD9ECFF), RGBA(0xF7FBFF)); p.rim = 0.5; return p }(),
            dark: { var p = darkKite; p.plate = (RGBA(0x1E2A5C), RGBA(0x0A0F26)); p.rim = 0.16; return p }()),
]
let FINAL = variants[0]

struct KiteParts { var tail: [Shape]; var kite: [Shape]; var crease: [Shape] }

/// The mark in icon-canvas coordinates. `small` = hinted layout for 16/32 px bitmaps.
func kiteParts(_ v: Variant, _ pal: Palette, small: Bool = false) -> KiteParts {
    var v = v
    if small { v.cx = 524; v.cy = 412; v.w *= 1.16; v.ht *= 1.16; v.hb *= 1.16 }
    let k = v.kite
    var tail: [Shape] = []
    let t0 = along(k.bottom, k.cross, small ? 40 : 12)
    let (c1, c2, end) = small ? (pt(k.bottom.x - 2, k.bottom.y + 70), pt(k.bottom.x - 30, k.bottom.y + 110), pt(k.bottom.x - 120, k.bottom.y + 130))
                              : (v.tail.c1, v.tail.c2, v.tail.end)
    let tailPaint = Paint.linear([(0, pal.tail.0), (1, pal.tail.1)], k.bottom, end)
    switch v.tailStyle {
    case .ribbon:
        tail.append(Shape(name: "tail", path: ribbon(t0, c1, c2, end, w0: small ? 46 : 7, w1: small ? 30 : v.tail.w1, peak: small ? 46 : v.tail.w0), paint: tailPaint))
    case .bows:
        tail.append(Shape(name: "string", path: ribbon(t0, c1, c2, end, w0: 5, w1: v.tail.w1, peak: v.tail.w0), paint: tailPaint))
        if !small {
            for (i, t) in [CGFloat(0.42), 0.8].enumerated() {
                let (p, d) = cubicAt(t0, c1, c2, end, t)
                let n = pt(-d.y, d.x), s: CGFloat = i == 0 ? 1 : 0.8
                let hw = 46 * s, hh = 26 * s // half-width across the string, half-height along it
                let a1 = pt(p.x + n.x * hw - d.x * hh, p.y + n.y * hw - d.y * hh), a2 = pt(p.x + n.x * hw + d.x * hh, p.y + n.y * hw + d.y * hh)
                let b1 = pt(p.x - n.x * hw - d.x * hh, p.y - n.y * hw - d.y * hh), b2 = pt(p.x - n.x * hw + d.x * hh, p.y - n.y * hw + d.y * hh)
                tail.append(Shape(name: "bow\(i)a", path: .poly([p, a1, a2]), paint: .linear([(0, pal.tl.1), (1, pal.bl.1)], p, a1)))
                tail.append(Shape(name: "bow\(i)b", path: .poly([p, b1, b2]), paint: .linear([(0, pal.br.0), (1, pal.br.1)], p, b1)))
            }
        }
    }
    let kite = [
        Shape(name: "facet-tl", path: .poly([k.left, k.top, k.cross]), paint: .linear([(0, pal.tl.0), (1, pal.tl.1)], k.top, lerp(k.left, k.cross, 0.5))),
        Shape(name: "facet-tr", path: .poly([k.top, k.right, k.cross]), paint: .linear([(0, pal.tr.0), (1, pal.tr.1)], k.top, k.right)),
        Shape(name: "facet-bl", path: .poly([k.left, k.cross, k.bottom]), paint: .linear([(0, pal.bl.0), (1, pal.bl.1)], k.cross, k.bottom)),
        Shape(name: "facet-br", path: .poly([k.cross, k.right, k.bottom]), paint: .linear([(0, pal.br.0), (1, pal.br.1)], lerp(k.cross, k.right, 0.3), k.bottom)),
    ]
    // Ridge highlight along the spine (the mountain fold), fading out toward the tail.
    var crease: [Shape] = []
    if pal.crease > 0 && !small {
        let w: CGFloat = 2.5, n = normal(k.top, k.bottom)
        let a = along(k.top, k.bottom, 6), b = along(k.bottom, k.top, 10)
        let quad = VPath.poly([pt(a.x - n.x * w, a.y - n.y * w), pt(a.x + n.x * w, a.y + n.y * w),
                               pt(b.x + n.x * w * 0.3, b.y + n.y * w * 0.3), pt(b.x - n.x * w * 0.3, b.y - n.y * w * 0.3)])
        crease.append(Shape(name: "crease", path: quad,
                            paint: .linear([(0, RGBA(0xFFFFFF, pal.crease)), (0.45, RGBA(0xFFFFFF, pal.crease * 0.5)), (1, RGBA(0xFFFFFF, 0))], a, b)))
    }
    return KiteParts(tail: tail, kite: kite, crease: crease)
}

/// Full icon scene on the Apple macOS grid (1024 canvas, 824 body at 100, continuous corners).
let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let body = squircle(bodyRect, radius: 185)
let toBody = CGAffineTransform(translationX: 100, y: 100).scaledBy(x: 824 / 1024, y: 824 / 1024)

func iconScene(_ v: Variant, dark: Bool, small: Bool = false) -> [Group] {
    let pal = v.palette(dark)
    var g: [Group] = []
    g.append(Group(name: "plate", shadow: Shadow(dx: 0, dy: 10, sigma: 11, color: RGBA(0x000000, dark ? 0.45 : 0.28)),
                   shapes: [Shape(name: "plate", path: body, paint: .linear([(0, pal.plate.0), (1, pal.plate.1)], pt(512, 100), pt(512, 924)))]))
    let parts = kiteParts(v, pal, small: small)
    let content = Group(name: "mark", shadow: Shadow(dx: 0, dy: 16, sigma: 16, color: pal.shadow), shapes: parts.tail + parts.kite)
    g.append(content.applying(toBody))
    if !parts.crease.isEmpty { g.append(Group(name: "crease", shapes: parts.crease).applying(toBody)) }
    return g
}

/// Inner rim of the plate: drawn separately (stroke inside the body), light on top, dark at the bottom.
func rimShape(_ pal: Palette, dark: Bool) -> (VPath, Paint) {
    (body, .linear([(0, RGBA(0xFFFFFF, pal.rim)), (0.45, RGBA(0xFFFFFF, 0)), (1, RGBA(0x000000, dark ? 0.35 : 0.1))], pt(512, 100), pt(512, 924)))
}

// MARK: - CoreGraphics renderer

func makeContext(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func gradient(_ stops: [(CGFloat, RGBA)]) -> CGGradient {
    CGGradient(colorsSpace: sRGB, colors: stops.map { $0.1.cg } as CFArray, locations: stops.map { $0.0 })!
}

/// Draws groups in a 1024-unit top-left space scaled to `px`.
func draw(_ ctx: CGContext, _ groups: [Group], px: CGFloat, rim: (VPath, Paint)? = nil) {
    let s = px / 1024
    ctx.saveGState()
    ctx.translateBy(x: 0, y: px); ctx.scaleBy(x: s, y: -s)
    ctx.setShouldAntialias(true); ctx.interpolationQuality = .high
    func fill(_ sh: Shape) {
        ctx.saveGState(); ctx.addPath(sh.path.cg)
        switch sh.paint {
        case let .solid(c): ctx.setFillColor(c.cg); ctx.fillPath()
        case let .linear(st, a, b):
            ctx.clip(); ctx.drawLinearGradient(gradient(st), start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case let .radial(st, c, r):
            ctx.clip(); ctx.drawRadialGradient(gradient(st), startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [.drawsAfterEndLocation])
        }
        ctx.restoreGState()
    }
    for (i, g) in groups.enumerated() {
        ctx.saveGState()
        if let sh = g.shadow {
            // shadow offset is in device space (y up), blur ≈ 2σ
            ctx.setShadow(offset: CGSize(width: sh.dx * s, height: -sh.dy * s), blur: sh.sigma * 2 * s, color: sh.color.cg)
        }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        g.shapes.forEach(fill)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        if i == 0, let (p, paint) = rim, case let .linear(st, a, b) = paint {
            ctx.saveGState()
            ctx.addPath(p.cg); ctx.clip()
            ctx.addPath(p.cg); ctx.setLineWidth(5); ctx.replacePathWithStrokedPath(); ctx.clip()
            ctx.drawLinearGradient(gradient(st), start: a, end: b, options: [])
            ctx.restoreGState()
        }
    }
    ctx.restoreGState()
}

func renderIcon(_ v: Variant, dark: Bool, px: Int) -> CGImage {
    // Render at 16 bits/channel, then convert to 8: CG dithers gradients drawn straight into 8-bit
    // contexts, and that noise roughly doubles the PNG size without being visible.
    let deep = CGContext(data: nil, width: px, height: px, bitsPerComponent: 16, bytesPerRow: 0, space: sRGB,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(deep, iconScene(v, dark: dark, small: px <= 32), px: CGFloat(px), rim: rimShape(v.palette(dark), dark: dark))
    let ctx = makeContext(px, px)
    ctx.draw(deep.makeImage()!, in: CGRect(x: 0, y: 0, width: px, height: px))
    return ctx.makeImage()!
}

func savePNG(_ img: CGImage, _ path: String) {
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil)
    precondition(CGImageDestinationFinalize(d), "could not write \(path)")
}

func label(_ ctx: CGContext, _ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: RGBA, weight: String = "") {
    let font = CTFontCreateWithName(("SF Pro Text" + weight) as CFString, size, nil)
    let attr = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cg])
    ctx.textPosition = pt(x, y); CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
}

// MARK: - comparison sheet

func compare(_ out: String) {
    // per variant row: [light half | dark half], each: 512, 128, 32, 16 + 32×4 / 16×8 magnified
    let half: CGFloat = 1180, rowH: CGFloat = 640, header: CGFloat = 70
    let W = Int(half * 2), H = Int(header + rowH * CGFloat(variants.count))
    let ctx = makeContext(W, H)
    ctx.setFillColor(RGBA(0xFFFFFF).cg); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    for dark in [false, true] {
        let x0: CGFloat = dark ? half : 0
        let bg = dark ? RGBA(0x1E1E20) : RGBA(0xF2F2F5), fg = dark ? RGBA(0xF5F5F7) : RGBA(0x1D1D1F)
        ctx.setFillColor(bg.cg); ctx.fill(CGRect(x: x0, y: 0, width: half, height: CGFloat(H)))
        label(ctx, dark ? "Dark" : "Light", x0 + 40, CGFloat(H) - 50, 30, fg, weight: " Semibold")
        for (ri, v) in variants.enumerated() {
            let top = CGFloat(H) - header - rowH * CGFloat(ri)    // CG origin bottom-left
            let y = top - rowH
            ctx.interpolationQuality = .high
            ctx.draw(renderIcon(v, dark: dark, px: 1024), in: CGRect(x: x0 + 30, y: y + 70, width: 512, height: 512))
            ctx.draw(renderIcon(v, dark: dark, px: 256), in: CGRect(x: x0 + 570, y: y + 330, width: 128, height: 128))
            ctx.interpolationQuality = .none
            let i32 = renderIcon(v, dark: dark, px: 32), i16 = renderIcon(v, dark: dark, px: 16)
            ctx.draw(renderIcon(v, dark: dark, px: 64), in: CGRect(x: x0 + 726, y: y + 362, width: 32, height: 32))
            ctx.draw(renderIcon(v, dark: dark, px: 32), in: CGRect(x: x0 + 786, y: y + 370, width: 16, height: 16))
            ctx.draw(i32, in: CGRect(x: x0 + 570, y: y + 90, width: 128, height: 128))
            ctx.draw(i16, in: CGRect(x: x0 + 730, y: y + 90, width: 128, height: 128))
            ctx.draw(i32, in: CGRect(x: x0 + 900, y: y + 362, width: 32, height: 32))
            ctx.draw(i16, in: CGRect(x: x0 + 960, y: y + 370, width: 16, height: 16))
            label(ctx, "\(v.key)  \(v.name)", x0 + 570, y + 560, 30, fg, weight: " Semibold")
            label(ctx, v.blurb, x0 + 570, y + 525, 17, fg.alpha(0.6))
            label(ctx, "128 pt   32 / 16 pt @2x   32 / 16 px @1x", x0 + 570, y + 300, 15, fg.alpha(0.55))
            label(ctx, "32 px ×4", x0 + 570, y + 64, 15, fg.alpha(0.55))
            label(ctx, "16 px ×8", x0 + 730, y + 64, 15, fg.alpha(0.55))
            label(ctx, "512", x0 + 30, y + 40, 15, fg.alpha(0.55))
        }
    }
    savePNG(ctx.makeImage()!, out)
}

// MARK: - SVG writer

final class SVG {
    var defs: [String] = [], body: [String] = [], n = 0
    func id(_ p: String) -> String { n += 1; return "\(p)\(n)" }
    func paint(_ p: Paint) -> String {
        switch p {
        case let .solid(c): return c.a < 1 ? "\(c.hex)\" fill-opacity=\"\(f(c.a))" : c.hex
        case let .linear(st, a, b):
            let i = id("g")
            let stops = st.map { "<stop offset=\"\(f($0.0))\" stop-color=\"\($0.1.hex)\"\($0.1.a < 1 ? " stop-opacity=\"\(String(format: "%.2f", $0.1.a))\"" : "")/>" }.joined()
            defs.append("<linearGradient id=\"\(i)\" x1=\"\(f(a.x))\" y1=\"\(f(a.y))\" x2=\"\(f(b.x))\" y2=\"\(f(b.y))\" gradientUnits=\"userSpaceOnUse\">\(stops)</linearGradient>")
            return "url(#\(i))"
        case let .radial(st, c, r):
            let i = id("r")
            let stops = st.map { "<stop offset=\"\(f($0.0))\" stop-color=\"\($0.1.hex)\" stop-opacity=\"\(String(format: "%.2f", $0.1.a))\"/>" }.joined()
            defs.append("<radialGradient id=\"\(i)\" cx=\"\(f(c.x))\" cy=\"\(f(c.y))\" r=\"\(f(r))\" gradientUnits=\"userSpaceOnUse\">\(stops)</radialGradient>")
            return "url(#\(i))"
        }
    }
    func shadow(_ s: Shadow) -> String {
        let i = id("s")
        defs.append("<filter id=\"\(i)\" x=\"-30%\" y=\"-30%\" width=\"160%\" height=\"170%\"><feDropShadow dx=\"\(f(s.dx))\" dy=\"\(f(s.dy))\" stdDeviation=\"\(f(s.sigma))\" flood-color=\"\(s.color.hex)\" flood-opacity=\"\(String(format: "%.2f", s.color.a))\"/></filter>")
        return i
    }
    func add(_ groups: [Group], comment: Bool = true) {
        for g in groups {
            let open = g.shadow.map { "<g filter=\"url(#\(shadow($0)))\">" } ?? "<g>"
            body.append("  " + open + (comment ? "<!-- \(g.name) -->" : ""))
            for s in g.shapes { body.append("    <path fill=\"\(paint(s.paint))\" d=\"\(s.path.svg)\"/>") }
            body.append("  </g>")
        }
    }
    func render(width: CGFloat, height: CGFloat, viewBox: String, title: String, note: String, style: String? = nil) -> String {
        var s = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(f(width))\" height=\"\(f(height))\" viewBox=\"\(viewBox)\">\n"
        s += "  <title>\(title)</title>\n  <!-- \(note) -->\n"
        if let style { s += "  <style>\(style)</style>\n" }
        if !defs.isEmpty { s += "  <defs>\n" + defs.map { "    " + $0 }.joined(separator: "\n") + "\n  </defs>\n" }
        return s + body.joined(separator: "\n") + "\n</svg>\n"
    }
}

func write(_ text: String, _ path: String) {
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! text.write(toFile: path, atomically: true, encoding: .utf8)
}

func logoSVG(dark: Bool) -> String {
    let v = FINAL, pal = v.palette(dark), svg = SVG()
    let groups = iconScene(v, dark: dark)
    svg.add([groups[0]])
    let (rp, rpaint) = rimShape(pal, dark: dark)
    let clip = svg.id("c")
    svg.defs.append("<clipPath id=\"\(clip)\"><path d=\"\(rp.svg)\"/></clipPath>")
    svg.body.append("  <path fill=\"none\" stroke=\"\(svg.paint(rpaint))\" stroke-width=\"10\" clip-path=\"url(#\(clip))\" d=\"\(rp.svg)\"/><!-- rim -->")
    svg.add(Array(groups.dropFirst()))
    return svg.render(width: 1024, height: 1024, viewBox: "0 0 1024 1024", title: "Kite",
                      note: "Kite app icon (\(dark ? "dark" : "light")), generated by scripts/logo/icon.swift. Apple macOS grid: 1024 canvas, 824 body, continuous corners.")
}

/// Bounding box of the mark (kite + tail) in icon-canvas units, padded.
func markBox(_ pad: CGFloat) -> CGRect {
    let p = kiteParts(FINAL, lightKite)
    var r = CGRect.null
    for s in p.tail + p.kite { r = r.union(s.path.cg.boundingBoxOfPath) }
    return r.insetBy(dx: -pad, dy: -pad)
}
func squareAround(_ r: CGRect) -> CGRect {
    let side = max(r.width, r.height)
    return CGRect(x: r.midX - side / 2, y: r.midY - side / 2, width: side, height: side)
}

/// Monochrome mark: one silhouette with the cross spars cut out; black, white in dark mode.
func markSVG() -> String {
    let v = FINAL, k = v.kite
    let box = squareAround(markBox(24))
    let spineEnd = along(k.bottom, k.top, 70)   // keep the tip solid so the tail grows out of it
    var s = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\" viewBox=\"\(f(box.minX)) \(f(box.minY)) \(f(box.width)) \(f(box.height))\">\n"
    s += "  <title>Kite mark</title>\n"
    s += "  <!-- Monochrome Kite mark, generated by scripts/logo/icon.swift. Black on light, white on dark\n"
    s += "       (prefers-color-scheme); as an NSImage use isTemplate = true; when inlining, set fill on .m. -->\n"
    s += "  <style>.m{fill:#000}@media (prefers-color-scheme:dark){.m{fill:#fff}}</style>\n"
    let m = "M\(f(box.minX)) \(f(box.minY))h\(f(box.width))v\(f(box.height))h-\(f(box.width))Z"
    s += "  <defs>\n    <mask id=\"spars\" maskUnits=\"userSpaceOnUse\" x=\"\(f(box.minX))\" y=\"\(f(box.minY))\" width=\"\(f(box.width))\" height=\"\(f(box.height))\">\n"
    s += "      <path fill=\"#fff\" d=\"\(m)\"/>\n"
    s += "      <g stroke=\"#000\" stroke-width=\"20\"><path d=\"M\(f(k.top.x)) \(f(k.top.y))L\(f(spineEnd.x)) \(f(spineEnd.y))\"/><path d=\"M\(f(k.left.x)) \(f(k.left.y))L\(f(k.right.x)) \(f(k.right.y))\"/></g>\n"
    s += "    </mask>\n  </defs>\n"
    s += "  <path class=\"m\" mask=\"url(#spars)\" d=\"\(k.outline.svg)\"/>\n"
    // tail: heavier than in the colour icon so it survives toolbar sizes; starts below the cut spine
    let t0 = along(k.bottom, k.cross, 30)
    let tail = ribbon(t0, v.tail.c1, v.tail.c2, v.tail.end, w0: 14, w1: 22, peak: 40)
    s += "  <path class=\"m\" d=\"\(tail.svg)\"/>\n</svg>\n"
    return s
}

/// Colour mark (no plate) for internal pages; slightly brighter in dark mode.
func pageMarkSVG() -> String {
    let box = squareAround(markBox(28))
    let svg = SVG()
    let p = kiteParts(FINAL, lightKite)
    svg.add([Group(name: "tail", shapes: p.tail), Group(name: "kite", shapes: p.kite), Group(name: "crease", shapes: p.crease)])
    let out = svg.render(width: 64, height: 64, viewBox: "\(f(box.minX)) \(f(box.minY)) \(f(box.width)) \(f(box.height))", title: "Kite",
                         note: "Kite colour mark for internal pages (works on light and dark), generated by scripts/logo/icon.swift.",
                         style: "@media (prefers-color-scheme:dark){svg{filter:brightness(1.12) saturate(1.05)}}")
    return out
}

func svgAll(_ root: String) {
    write(logoSVG(dark: false), root + "/docs/logo/kite-logo.svg")
    write(logoSVG(dark: true), root + "/docs/logo/kite-logo-dark.svg")
    write(markSVG(), root + "/docs/logo/kite-mark.svg")
    write(pageMarkSVG(), root + "/Resources/Pages/kite-logo.svg")
}

// MARK: - legacy iconset (pre-macOS 26 fallback)

func iconset(_ dir: String) {
    try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for (pts, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
        for sc in scales {
            let px = pts * sc
            savePNG(renderIcon(FINAL, dark: false, px: px), "\(dir)/icon_\(pts)x\(pts)\(sc == 2 ? "@2x" : "").png")
        }
    }
}

// MARK: - Icon Composer bundle (.icon)

/// One SVG layer on the 1024 canvas.
func layerSVG(_ shapes: [Shape]) -> String {
    let svg = SVG()
    for s in shapes { svg.body.append("  <path fill=\"\(svg.paint(s.paint))\" d=\"\(s.path.svg)\"/>") }
    var out = svg.render(width: 1024, height: 1024, viewBox: "0 0 1024 1024", title: shapes.map(\.name).joined(separator: " "), note: "Kite icon layer, generated by scripts/logo/icon.swift")
    out = out.replacingOccurrences(of: "  <title>[^<]*</title>\n  <!--[^>]*-->\n", with: "", options: .regularExpression)
    return out
}

func jsonGradient(_ a: RGBA, _ b: RGBA) -> String {
    """
    { "linear-gradient" : [ "\(a.json)", "\(b.json)" ], "orientation" : { "start" : { "x" : 0.5, "y" : 0 }, "stop" : { "x" : 0.5, "y" : 1 } } }
    """
}

func iconBundle(_ dir: String) {
    let v = FINAL
    try? FileManager.default.removeItem(atPath: dir)
    try! FileManager.default.createDirectory(atPath: dir + "/Assets", withIntermediateDirectories: true)
    // Layers carry their own colours. Dark = dark plate + the system's dark treatment of the layers
    // (actool ignores per-appearance layer images); tinted/clear get explicit grey levels below.
    let light = kiteParts(v, lightKite)
    write(layerSVG(light.tail), "\(dir)/Assets/tail.svg")
    for s in light.kite { write(layerSVG([s]), "\(dir)/Assets/\(s.name).svg") }
    write(layerSVG(light.crease), "\(dir)/Assets/crease.svg")
    // tinted: grey levels keep the fold readable once the system maps luminance to the tint
    let tintedGrey = ["facet-tl": 1.0, "facet-tr": 0.78, "facet-bl": 0.9, "facet-br": 0.64, "tail": 0.85]
    func layer(_ name: String, tinted: Double, glass: Bool = true) -> String {
        """
                {
                  "glass" : \(glass),
                  "image-name" : "\(name).svg",
                  "name" : "\(name)",
                  "fill-specializations" : [ { "appearance" : "tinted", "value" : { "solid" : "extended-gray:\(String(format: "%.2f", tinted)),1.00000" } } ]
                }
        """
    }
    let kiteLayers = ["facet-tl", "facet-tr", "facet-bl", "facet-br"].reversed().map { layer($0, tinted: tintedGrey[$0]!) }
    let json = """
    {
      "fill-specializations" : [
        { "value" : \(jsonGradient(lightKite.plate.0, lightKite.plate.1)) },
        { "appearance" : "dark", "value" : \(jsonGradient(darkKite.plate.0, darkKite.plate.1)) }
      ],
      "groups" : [
        {
          "name" : "Crease",
          "layers" : [
            { "glass" : false, "image-name" : "crease.svg", "name" : "crease", "blend-mode" : "plus-lighter",
              "opacity-specializations" : [ { "value" : 1 }, { "appearance" : "dark", "value" : 0.8 }, { "appearance" : "tinted", "value" : 0.6 } ] }
          ],
          "lighting" : "combined",
          "shadow" : { "kind" : "none", "opacity" : 0 },
          "specular" : false,
          "translucency" : { "enabled" : false, "value" : 0 }
        },
        {
          "name" : "Kite",
          "layers" : [
    \(kiteLayers.joined(separator: ",\n"))
          ],
          "lighting" : "combined",
          "shadow" : { "kind" : "layer-color", "opacity" : 0.5 },
          "specular" : true,
          "translucency" : { "enabled" : true, "value" : 0.15 }
        },
        {
          "name" : "Tail",
          "layers" : [
    \(layer("tail", tinted: tintedGrey["tail"]!))
          ],
          "lighting" : "combined",
          "shadow" : { "kind" : "layer-color", "opacity" : 0.5 },
          "specular" : true,
          "translucency" : { "enabled" : true, "value" : 0.15 }
        }
      ],
      "supported-platforms" : { "squares" : [ "macOS" ] }
    }

    """
    write(json, dir + "/icon.json")
}

// MARK: - DMG background

/// DMG window art, 600×440 pt (the window shows the top 600×400; the extra 40 pt only appears if a
/// Finder title bar is shorter than macOS 26's 32 pt). Twilight-sky mid-tone so Finder's icon labels
/// (black or white, depending on version/appearance) stay readable; a kite-string arrow from the app
/// slot (150,196) to Applications (450,196); a quiet caption.
func dmgBackground(scale: CGFloat) -> CGImage {
    let W = Int(600 * scale), H = Int(440 * scale)
    // opaque RGB: no alpha channel in the PNG, and vertical-only gradients keep it small
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: scale, y: -scale)   // top-left points
    // twilight sky; ~#6A73B4 (relative luminance ≈ 0.18: 4.5:1 for black and white text) behind the labels at y ≈ 280
    // painted one device row at a time: CG dithers its gradients, which bloats PNG/TIFF 3×
    let stops: [(CGFloat, RGBA)] = [(0, RGBA(0x929DDD)), (0.64, RGBA(0x6A73B4)), (1, RGBA(0x5960A0))]
    for row in 0..<H {
        let y = (CGFloat(row) + 0.5) / CGFloat(H)
        let i = y < stops[1].0 ? 0 : 1, u = (y - stops[i].0) / (stops[i + 1].0 - stops[i].0)
        let a = stops[i].1, b = stops[i + 1].1
        ctx.setFillColor(CGColor(srgbRed: a.r + (b.r - a.r) * u, green: a.g + (b.g - a.g) * u, blue: a.b + (b.b - a.b) * u, alpha: 1))
        ctx.fill(CGRect(x: 0, y: CGFloat(row) / scale, width: 600, height: 1 / scale))
    }
    // a large, faint origami kite drifting off the top-right corner (same geometry as the icon)
    let k = Kite(cx: 0, cy: 0, w: 214, ht: 194, hb: 388, angle: -14)
    let t = CGAffineTransform(translationX: 562, y: -38).scaledBy(x: 0.36, y: 0.36)
    func facet(_ p: [CGPoint], _ a: CGFloat) {
        ctx.addPath(VPath.poly(p).applying(t).cg); ctx.setFillColor(RGBA(0xFFFFFF, a).cg); ctx.fillPath()
    }
    facet([k.left, k.top, k.cross], 0.16); facet([k.top, k.right, k.cross], 0.09)
    facet([k.left, k.cross, k.bottom], 0.12); facet([k.cross, k.right, k.bottom], 0.06)
    let tail = ribbon(along(k.bottom, k.cross, 12), pt(k.bottom.x - 8, k.bottom.y + 70), pt(k.bottom.x - 40, k.bottom.y + 120),
                      pt(k.bottom.x - 170, k.bottom.y + 128), w0: 7, w1: 10, peak: 26)
    ctx.addPath(tail.applying(t).cg); ctx.setFillColor(RGBA(0xFFFFFF, 0.08).cg); ctx.fillPath()
    // kite-string arrow: its ink is centred in the gap between the two icons, which is not the window's centre
    // (icons centred at 150 and 450, y 196; the app's tile ends at x = 202, the folder starts at 391)
    let a = pt(-68, 0), b = pt(68, 0), c1 = pt(-34, -32), c2 = pt(34, -32)
    func at(_ t: CGFloat) -> CGPoint {
        let u = 1 - t, w = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
        return pt(w[0] * a.x + w[1] * c1.x + w[2] * c2.x + w[3] * b.x, w[0] * a.y + w[1] * c1.y + w[2] * c2.y + w[3] * b.y)
    }
    let d = hypot(b.x - c2.x, b.y - c2.y), ux = (b.x - c2.x) / d, uy = (b.y - c2.y) / d
    func wing(_ deg: CGFloat) -> CGPoint {
        let r = deg * .pi / 180, l: CGFloat = 13
        return pt(b.x - l * (ux * cos(r) - uy * sin(r)), b.y - l * (ux * sin(r) + uy * cos(r)))
    }
    // evenly spaced dots that stop short of the arrowhead, so none shows between its wings
    let curve = (0...1000).map { at(CGFloat($0) / 1000) }
    var lengths: [CGFloat] = [0]
    for i in 1..<curve.count { lengths.append(lengths[i - 1] + hypot(curve[i].x - curve[i - 1].x, curve[i].y - curve[i - 1].y)) }
    let reach = lengths.last! - 20, count = Int((reach / 9).rounded())
    let dots = (0...count).map { n in curve[lengths.firstIndex { $0 >= reach * CGFloat(n) / CGFloat(count) }!] }
    let ink = dots + [b, wing(40), wing(-40)]
    let midX = (ink.map(\.x).min()! + ink.map(\.x).max()!) / 2, midY = (ink.map(\.y).min()! + ink.map(\.y).max()!) / 2
    ctx.saveGState()
    ctx.translateBy(x: (202 + 391) / 2 - midX, y: 196 - midY)
    ctx.setFillColor(RGBA(0xFFFFFF, 0.9).cg); ctx.setStrokeColor(RGBA(0xFFFFFF, 0.9).cg)
    for p in dots { ctx.fillEllipse(in: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)) }
    ctx.setLineWidth(3); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.move(to: wing(40)); ctx.addLine(to: b); ctx.addLine(to: wing(-40)); ctx.strokePath()
    ctx.restoreGState()
    // caption (flip back for text)
    ctx.saveGState(); ctx.translateBy(x: 0, y: 440); ctx.scaleBy(x: 1, y: -1)
    let font = CTFontCreateWithName("SF Pro Text Medium" as CFString, 13, nil)
    let attr = NSAttributedString(string: "Drag Kite to Applications", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): RGBA(0xFFFFFF, 0.82).cg,
        NSAttributedString.Key(kCTKernAttributeName as String): 0.2])
    let line = CTLineCreateWithAttributedString(attr)
    let w = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.textPosition = pt(300 - CGFloat(w) / 2, 440 - 356); CTLineDraw(line, ctx)
    ctx.restoreGState()
    return ctx.makeImage()!
}

// MARK: - main

let args = CommandLine.arguments
guard args.count >= 2 else { print("see header for usage"); exit(2) }
switch args[1] {
case "compare": compare(args[2])
case "png":
    let v = variants.first { $0.key == args[2] } ?? FINAL
    savePNG(renderIcon(v, dark: args[3] == "dark", px: Int(args[4])!), args[5])
case "sheet":
    // labelled row of ictool renders: sheet <out.png> Default.png Dark.png …
    let files = Array(args[3...]), cell: CGFloat = 300, W = Int(cell) * files.count, H = 360
    let ctx = makeContext(W, H)
    for (i, file) in files.enumerated() {
        let name = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        let dark = name.contains("Dark")
        let x = CGFloat(i) * cell
        ctx.setFillColor((dark ? RGBA(0x1E1E20) : RGBA(0xECECEF)).cg); ctx.fill(CGRect(x: x, y: 0, width: cell, height: CGFloat(H)))
        if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            ctx.interpolationQuality = .high
            ctx.draw(im, in: CGRect(x: x + 22, y: 82, width: 256, height: 256))
        }
        label(ctx, name == "Default" ? "Light (Default)" : name, x + 22, 36, 20, dark ? RGBA(0xF5F5F7) : RGBA(0x1D1D1F), weight: " Medium")
    }
    savePNG(ctx.makeImage()!, args[2])
case "svg": svgAll(args[2])
case "iconset": iconset(args[2])
case "icon": iconBundle(args[2])
case "dmg":
    savePNG(dmgBackground(scale: 1), args[2] + "/background.png")
    savePNG(dmgBackground(scale: 2), args[2] + "/background@2x.png")
default: print("unknown command \(args[1])"); exit(2)
}
