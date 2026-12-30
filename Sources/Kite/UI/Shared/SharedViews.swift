import AppKit

// Small view building blocks the shared components and the chromes use.

/// Flipped, layer-backed view that tracks hover and press. Subclasses paint in
/// `updateLayer()` (no `draw(_:)`).
class HoverView: NSView {
    private(set) var isHovered = false
    private(set) var isPressed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false); setPressed(false) }

    func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        hoverChanged()
        needsDisplay = true
    }

    func setPressed(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        needsDisplay = true
    }

    /// Hover changed (show/hide accessory buttons…).
    func hoverChanged() {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovered = false; isPressed = false }
    }
}

/// A layer that shows either an image (favicons) or a tinted glyph (SF Symbol
/// used as a mask over the background color, so retinting costs nothing).
final class SymbolLayer: CALayer {
    private let maskLayer = CALayer()
    private(set) var symbolName: String?
    private var symbolKey = ""

    override init() {
        super.init()
        maskLayer.contentsGravity = .center
        contentsGravity = .resizeAspect
        actions = ["contents": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(),
                   "opacity": NSNull(), "hidden": NSNull()]
        maskLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows an image; clears any glyph.
    @MainActor func setImage(_ image: NSImage?) {
        symbolName = nil
        symbolKey = ""
        mask = nil
        backgroundColor = nil
        contents = image
    }

    /// Shows a tinted symbol (or emoji, if `name` is not a symbol).
    @MainActor func setSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, scale: CGFloat) {
        let key = "\(name)|\(size)|\(weight.rawValue)|\(scale)"
        guard key != symbolKey else { return }
        symbolKey = key
        symbolName = name
        contentsScale = scale
        if let (image, imageSize) = SymbolImages.mask(name, size: size, weight: weight, scale: scale) {
            contents = nil
            maskLayer.contents = image
            maskLayer.contentsScale = scale
            maskLayer.bounds = CGRect(origin: .zero, size: imageSize)
            mask = maskLayer
            layoutMask()
        } else {
            // Emoji: drawn in color, not tinted.
            mask = nil
            backgroundColor = nil
            contents = SymbolImages.emoji(name, size: size)
        }
    }

    var tint: CGColor? {
        get { backgroundColor }
        set { if mask != nil { backgroundColor = newValue } }
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        layoutMask()
    }

    private func layoutMask() {
        guard mask != nil else { return }
        maskLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// A plain flipped container.
class FlippedLayerView: NSView {
    override var isFlipped: Bool { true }
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Symbol and emoji images, rendered once and shared.
@MainActor
enum SymbolImages {
    private static var symbols: [String: NSImage] = [:]
    private static var masks: [String: (CGImage, NSSize)] = [:]

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)"
        if let cached = symbols[key] { return cached }
        guard let image = makeSymbol(name, size: size, weight: weight) else { return nil }
        symbols[key] = image
        return image
    }

    /// Also used off the main thread (LaunchWarmup): a new image, not cached.
    nonisolated static func makeSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }

    nonisolated static func maskKey(_ name: String, size: CGFloat, weight: NSFont.Weight, scale: CGFloat) -> String {
        "\(name)|\(size)|\(weight.rawValue)|\(scale)"
    }

    /// Alpha mask of a symbol (or an emoji/text glyph) at the given scale, for a
    /// tinted `CALayer` (background color + mask): recoloring is then free.
    static func mask(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular,
                     scale: CGFloat) -> (CGImage, NSSize)? {
        let key = maskKey(name, size: size, weight: weight, scale: scale)
        if let cached = masks[key] { return cached }
        let mask: (CGImage, NSSize)
        if let warm = LaunchWarmup.takeMask(key) {
            mask = (warm.image, warm.size)   // drawn at launch on another core (LaunchWarmup)
        } else {
            guard let image = symbol(name, size: size, weight: weight),
                  let cg = render(image.size, scale: scale, { image.draw(in: NSRect(origin: .zero, size: image.size)) })
            else { return nil }
            mask = (cg, image.size)
        }
        masks[key] = mask
        LaunchWarmup.noteMask(name, size: size, weight: weight, scale: scale)
        return mask
    }

    /// Thread-safe (its own bitmap context; `NSGraphicsContext.current` is per thread).
    nonisolated static func render(_ size: NSSize, scale: CGFloat, _ draw: () -> Void) -> CGImage? {
        let width = max(1, Int(ceil(size.width * scale))), height = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    /// An emoji drawn to an image (space icons can be emoji).
    static func emoji(_ text: String, size: CGFloat) -> NSImage {
        let key = "emoji|\(text)|\(size)"
        if let cached = symbols[key] { return cached }
        let font = NSFont.systemFont(ofSize: size)
        let string = NSAttributedString(string: text, attributes: [.font: font])
        let bounds = string.size()
        let image = NSImage(size: NSSize(width: ceil(bounds.width), height: ceil(bounds.height)), flipped: false) { rect in
            string.draw(at: .zero)
            return true
        }
        symbols[key] = image
        return image
    }
}

extension CATransaction {
    static func withoutAnimation(_ body: () -> Void) {
        begin()
        setDisableActions(true)
        body()
        commit()
    }
}
