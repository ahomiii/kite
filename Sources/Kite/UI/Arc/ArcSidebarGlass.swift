import AppKit

// The colorful sidebar's surface, after Thunder's SidebarGlass.swift (matyasrathonyi/thunder).
//
// The render server draws all of it: the page card's layer tree a second time, mirrored and
// stretched under the sidebar, then blurred and color mapped (`ArcGlassMap`) as it composes
// the frame. So the sidebar is always the page that is on screen in that very frame, through
// scrolling, videos, navigations and tab switches. Nothing sampled is ever painted here.

/// Holds the page card and, beside it (left or right) or above it, the card's own edge stretched to the window's edge.
final class ArcPageSheet: ArcFlippedView {
    /// Page points per sidebar point in the mirror: 228 pt of sidebar show the page's first 11.4 pt.
    static let stretch: CGFloat = 20

    private var replicator: CAReplicatorLayer { layer as! CAReplicatorLayer }
    /// The card the mirror was set up for (`zone` is the strip left of it).
    private var card: NSRect = .zero
    private var height: CGFloat = 0
    /// The card's edge that is mirrored (the sidebar's side).
    var edge: PageEdge {
        didSet { if edge != oldValue { card = .zero; set(card: lastCard, mirrors: lastMirrors) } }
    }
    private var lastCard: NSRect = .zero, lastMirrors = false
    /// How far the mirror reaches out of the card: the strip beside (or above) it.
    var zone: CGFloat {
        switch edge {
        case .top: card.minY
        case .leading: card.minX
        case .trailing: bounds.width - card.maxX
        }
    }
    /// False while the sidebar is hidden or flat.
    private(set) var mirrors = false

    init(edge: PageEdge = .leading) {
        self.edge = edge
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        replicator.instanceCount = 1
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func makeBackingLayer() -> CALayer { CAReplicatorLayer() }
    /// Clicks in the strip go to whatever is above it (the sidebar); the card takes its own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    func set(card: NSRect, mirrors: Bool) {
        lastCard = card
        lastMirrors = mirrors
        let room: CGFloat = switch edge {
        case .top: card.minY
        case .leading: card.minX
        case .trailing: bounds.width - card.maxX
        }
        let mirrors = mirrors && room > 0 && card.height > 0
        guard card != self.card || bounds.height != height || mirrors != self.mirrors else { return }
        self.card = card
        height = bounds.height
        self.mirrors = mirrors
        CATransaction.arcWithoutAnimation {
            // x' = edge - stretch · (x - edge): the card's edge stays put, its first columns spread outwards
            // (leftwards from its left edge, rightwards from its right edge).
            // y' fills the window's height, so the margins above and below the card have no seam of their own.
            // (The top edge: the same upwards, as wide as the card.)
            let tall = card.height > 0 ? bounds.height / card.height : 1
            let x = edge == .trailing ? card.maxX : card.minX
            var transform = CATransform3DMakeTranslation(-x, -card.minY, 0)
            transform = CATransform3DConcat(transform, edge == .top ? CATransform3DMakeScale(1, -Self.stretch, 1) : CATransform3DMakeScale(-Self.stretch, tall, 1))
            replicator.instanceTransform = CATransform3DConcat(transform, edge == .top
                ? CATransform3DMakeTranslation(x, card.minY, 0) : CATransform3DMakeTranslation(x, 0, 0))
            replicator.instanceCount = mirrors ? 2 : 1
        }
    }
}

/// The sidebar's ground: whatever is under it (the mirrored edge docked, the page itself
/// revealed), blurred until only its colors are left, then color mapped for the ink.
final class ArcSidebarGround: NSView {
    /// Standard deviation of the blur, in points. Wide enough that a line of text, a border or
    /// the outline of a picture at the page's edge leaves no streak.
    static let blur: CGFloat = 50
    /// Along the top edge, where pictures scroll by side by side with plain ground: wide enough
    /// that one passes as a soft tint, not a patch.
    static let topBlur: CGFloat = 100
    private let blur: CGFloat

    /// Nil until the ground is first shown: its filters are made then.
    private(set) var map: ArcGlassMap?
    private var space: NSColorSpace?
    /// Without Core Animation's filters (never seen so far): one even veil instead of the map.
    private let veil = CALayer()

    init(edge: PageEdge = .leading) {
        blur = edge == .top ? Self.topBlur : Self.blur
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        veil.isHidden = true
        layer?.addSublayer(veil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.arcWithoutAnimation { veil.frame = bounds }
    }

    /// Shows the ground over `rect` (its superview's coordinates) with rounded corners.
    ///
    /// `fromLeftEdge`: the ground itself starts at the window's left edge and only `rect` of it is
    /// shown. A ground whose layer starts further right (the sidebar on the right) comes out pure
    /// white in the light appearance: Core Animation's blur reads the wrong part of the window
    /// (measured on macOS 27; from the left edge, and in the dark appearance, it is right).
    func show(_ rect: NSRect, radius: CGFloat, fromLeftEdge: Bool) {
        if fromLeftEdge {
            // As wide as the window: a floating sidebar slides in from past its right edge.
            frame = NSRect(x: 0, y: rect.minY, width: superview?.bounds.width ?? rect.maxX, height: rect.height)
            if layer?.mask !== cutout { layer?.mask = cutout }
            layer?.cornerRadius = 0
            cutout.frame = CGRect(x: rect.minX, y: 0, width: rect.width, height: rect.height)
            cutout.cornerRadius = radius
        } else {
            if layer?.mask != nil { layer?.mask = nil }
            frame = rect
            layer?.cornerRadius = radius
        }
    }

    /// The floating sidebar's slide: the ground follows it in the same animation.
    func slide(to rect: NSRect, fromLeftEdge: Bool, duration: TimeInterval, curve: CAMediaTimingFunction) {
        guard fromLeftEdge else { animator().frame = rect; return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(curve)
        cutout.frame = CGRect(x: rect.minX - frame.minX, y: rect.minY - frame.minY, width: rect.width, height: rect.height)
        CATransaction.commit()
    }

    /// What `show(_:radius:fromLeftEdge:)` shows of the ground.
    private let cutout: CALayer = {
        let layer = CALayer()
        layer.backgroundColor = NSColor.black.cgColor
        layer.cornerCurve = .continuous
        return layer
    }()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }
    /// Another display, or another color profile.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
    }
    private func refresh() {
        guard let map, window?.colorSpace != space else { return }
        self.map = nil
        set(map)
    }

    func set(_ map: ArcGlassMap) {
        guard map != self.map else { return }
        self.map = map
        space = window?.colorSpace
        CATransaction.arcWithoutAnimation {
            let blur = Self.filter("gaussianBlur", ["inputRadius": self.blur, "inputNormalizeEdges": true, "inputDither": true])
            let colors = map.image(in: space?.cgColorSpace).flatMap { Self.filter("lut", ["inputColorMap": $0, "inputScale": 1]) }
            if let blur {
                layer?.backgroundFilters = [blur, colors].compactMap { $0 }
            } else if backgroundFilters.isEmpty {
                layerUsesCoreImageFilters = true
                // Clamped first, so the blur does not darken toward the window's edges.
                let clamp = CIFilter(name: "CIAffineClamp", parameters: [kCIInputTransformKey: NSAffineTransform()])
                let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: self.blur])
                backgroundFilters = [clamp, blur].compactMap { $0 }
            }
            veil.isHidden = (blur != nil && colors != nil) || map == .live
            veil.backgroundColor = NSColor(white: map == .dark ? 0 : 1, alpha: map == .dark ? 0.62 : 0.55).cgColor
        }
    }

    /// Core Animation's own filters, the ones the system's materials are made of. The class is
    /// not public: it is looked up by name, and only used when it knows the filter and its inputs.
    private static func filter(_ name: String, _ inputs: [String: Any]) -> NSObject? {
        let make = NSSelectorFromString("filterWithType:"), keys = NSSelectorFromString("inputKeys")
        guard let type = NSClassFromString("CAFilter") as? NSObject.Type, type.responds(to: make),
              let filter = type.perform(make, with: name)?.takeUnretainedValue() as? NSObject, filter.responds(to: keys),
              let known = filter.perform(keys)?.takeUnretainedValue() as? [String],
              inputs.keys.allSatisfy({ known.contains($0) || $0 == "inputDither" }) else { return nil }
        for (key, value) in inputs where known.contains(key) { filter.setValue(value, forKey: key) }
        return filter
    }
}
