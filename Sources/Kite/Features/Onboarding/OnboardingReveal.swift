import AppKit

/// The end of setup, the one authored motion of the welcome: the page dissolves (a slight
/// lift as it fades), the browser's chrome fades in behind it while its tab list slides in
/// from its edge (Vertical: the sidebar from its side; Horizontal: the tab strip and toolbar
/// from the top). With Reduce Motion everything only fades.
///
/// Every move is a Core Animation animation from an offset to the views' own place (their
/// model values never change), so layout, resizing or a click during it can't leave a view
/// out of place.
@MainActor
enum OnboardingReveal {
    /// Seconds (before `Motion.scaled`).
    static let pageFade: TimeInterval = 0.45
    static let chromeFade: TimeInterval = 0.32
    static let slide: TimeInterval = 0.65
    /// A strong ease-out: quick to leave, long to settle.
    static let settle = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)

    /// Runs the reveal; `done` once everything is in place (the page is gone by then).
    static func run(chrome: BrowserChrome, overlay: NSView, done: @escaping () -> Void) {
        let reduce = Motion.reduceMotion
        let root = chrome.view
        root.alphaValue = 1
        overlay.alphaValue = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
        // The page: fades, lifting a little toward the viewer.
        if let layer = overlay.layer {
            layer.add(fade(from: 1, to: 0, duration: pageFade * (reduce ? 0.7 : 1)), forKey: "kite.reveal.fade")
            if !reduce { layer.add(move(scaled(layer, 1.025), duration: pageFade), forKey: "kite.reveal.lift") }
        }
        // The chrome: in behind it.
        if let layer = root.layer { layer.add(fade(from: 0, to: 1, duration: chromeFade), forKey: "kite.reveal.fade") }
        if !reduce {
            for (view, offset) in edges(of: chrome) {
                guard let layer = view.layer else { continue }
                layer.add(move(CATransform3DMakeTranslation(offset.width, offset.height, 0), duration: slide), forKey: "kite.reveal.slide")
            }
        }
        CATransaction.commit()
    }

    // MARK: Parts

    /// The tab list's views and where each starts (offset in its superview's layer space).
    static func edges(of chrome: BrowserChrome) -> [(NSView, CGSize)] {
        if let arc = chrome as? ArcChrome, let sidebar = arc.sidebar, !arc.sidebarHidden, sidebar.frame.width > 0 {
            let fromLeading = sidebar.frame.midX < arc.view.bounds.midX
            return [(sidebar, CGSize(width: (fromLeading ? -1 : 1) * min(sidebar.frame.width, 120), height: 0))]
        }
        if let brave = chrome as? BraveChrome {
            let bars: [NSView?] = [brave.strip, brave.toolbar, brave.bookmarksBar?.isHidden == false ? brave.bookmarksBar : nil]
            return bars.compactMap { $0 }.map { view in
                (view, CGSize(width: 0, height: down(view.layer) * -min(view.frame.maxY, 36)))
            }
        }
        return []
    }

    // MARK: Animations

    private static func fade(from: CGFloat, to: CGFloat, duration: TimeInterval) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = Motion.scaled(duration)
        animation.timingFunction = settle
        return animation
    }

    /// From `transform` to the layer's own (identity).
    private static func move(_ transform: CATransform3D, duration: TimeInterval) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: transform)
        animation.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        animation.duration = Motion.scaled(duration)
        animation.timingFunction = settle
        return animation
    }

    /// A scale about the layer's center, whatever its anchor point.
    private static func scaled(_ layer: CALayer, _ factor: CGFloat) -> CATransform3D {
        let b = layer.bounds
        let dx = b.midX - (b.minX + layer.anchorPoint.x * b.width), dy = b.midY - (b.minY + layer.anchorPoint.y * b.height)
        var t = CATransform3DMakeTranslation(dx, dy, 0)
        t = CATransform3DScale(t, factor, factor, 1)
        return CATransform3DTranslate(t, -dx, -dy, 0)
    }

    /// 1 where +y moves `layer` down on screen (its superlayers flip the geometry an odd
    /// number of times, as AppKit does for flipped views), -1 where +y moves it up.
    static func down(_ layer: CALayer?) -> CGFloat {
        var flipped = false
        var parent = layer?.superlayer
        while let current = parent {
            if current.isGeometryFlipped { flipped.toggle() }
            parent = current.superlayer
        }
        return flipped ? 1 : -1
    }
}
