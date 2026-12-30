import AppKit

/// Kite's motion vocabulary: standard durations, curves and springs, and a few
/// Core Animation helpers every component uses, so transitions feel alike in
/// every preset and stay smooth at 120 Hz.
///
/// Rules (see docs/presets.md ▸ Motion):
/// - Snappy first: an animation starts in the same frame as the input, the
///   state it shows changes at once, and nothing takes longer than ~0.2 s.
/// - Animate layer properties (opacity, transform, background color) with Core
///   Animation; the render server runs them off the main thread. Never animate a
///   web view's frame (WebKit would relayout the page every frame) and never
///   drive an animation from a timer.
/// - Set the final (model) value at once and add an explicit animation from the
///   current on-screen (presentation) value, so state is never "in between" and
///   an interrupted animation picks up where it is.
/// - Enter: ease-out or a critically damped spring. Exit: shorter, ease-in.
/// - Reduce Motion (System Settings ▸ Accessibility ▸ Display): no movement or
///   scaling, fades only.
/// - Nothing runs when nothing changes: no repeating animations except a loading
///   indicator while loading.
@MainActor
enum Motion {
    /// Standard durations (seconds).
    enum Duration {
        /// Highlights, hover, the link bubble.
        static let micro: TimeInterval = 0.08
        /// Exits and small fades.
        static let short: TimeInterval = 0.12
        /// Overlays and panels appearing.
        static let medium: TimeInterval = 0.18
        /// Large moves: page zoom (fullscreen, Peek → tab), preset crossfade.
        static let long: TimeInterval = 0.2
    }

    /// Decelerating curve for things entering or moving into place.
    nonisolated static var easeOut: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1) }
    /// Accelerating curve for things leaving.
    nonisolated static var easeIn: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1) }
    /// Symmetric curve for crossfades and moves between two resting states.
    nonisolated static var easeInOut: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1) }

    /// True when the user asked for less motion: transitions fade instead of moving.
    static var reduceMotion: Bool {
        #if DEBUG
        if let reduceMotionOverride { return reduceMotionOverride }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    #if DEBUG
    /// Self-tests force Reduce Motion on or off.
    static var reduceMotionOverride: Bool?
    /// `-KiteSlowAnimations <factor>` stretches every Kite animation (like the
    /// Simulator's slow animations) to inspect them frame by frame.
    static let slowFactor: Double = {
        let value = Double(LaunchArguments.string("KiteSlowAnimations") ?? "") ?? 1
        return value > 1 ? value : 1
    }()
    #else
    static let slowFactor: Double = 1
    #endif

    /// Wall-clock length of an animation of `duration`.
    static func scaled(_ duration: TimeInterval) -> TimeInterval { duration * slowFactor }

    // MARK: Building blocks

    /// A critically damped spring (no overshoot unless `bounce` > 0) that feels
    /// like `duration` (SwiftUI's `.smooth`); it runs until it settles.
    static func spring(_ keyPath: String, duration: TimeInterval = Duration.medium, bounce: CGFloat = 0) -> CASpringAnimation {
        let spring = CASpringAnimation.kite(perceptualDuration: scaled(duration), bounce: bounce)
        spring.keyPath = keyPath
        spring.duration = spring.settlingDuration
        return spring
    }

    static func basic(_ keyPath: String, duration: TimeInterval, curve: CAMediaTimingFunction = easeOut) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.duration = scaled(duration)
        animation.timingFunction = curve
        return animation
    }

    // MARK: Transforms

    /// Scales by `scale` about the layer's center (AppKit view layers are
    /// anchored at their origin, plain layers at their center).
    static func scale(_ scale: CGFloat, of layer: CALayer, dx: CGFloat = 0, dy: CGFloat = 0) -> CATransform3D {
        let size = layer.bounds.size
        let anchor = layer.anchorPoint
        let tx = (0.5 - anchor.x) * size.width * (1 - scale) + dx
        let ty = (0.5 - anchor.y) * size.height * (1 - scale) + dy
        return CATransform3DScale(CATransform3DMakeTranslation(tx, ty, 0), scale, scale, 1)
    }

    /// `distance` points toward the bottom of the screen (negative: up) as a y
    /// offset for `view`'s layer transform. AppKit keeps a view's layer frame
    /// equal to its frame in the superview, so the layer's y axis runs the way
    /// the superview's does (true even before the layer joins the layer tree,
    /// which happens at the next display pass).
    static func down(_ distance: CGFloat, for view: NSView) -> CGFloat {
        view.superview?.isFlipped == true ? distance : -distance
    }

    /// The transform that makes a layer at `frame` cover `rect` (both in its
    /// superlayer's coordinates), scaling about its anchor point.
    static func transform(from frame: CGRect, onto rect: CGRect, anchor: CGPoint) -> CATransform3D {
        guard frame.width > 0, frame.height > 0 else { return CATransform3DIdentity }
        let sx = rect.width / frame.width, sy = rect.height / frame.height
        // The anchor point stays fixed under scaling; move it to where it lands in `rect`.
        let from = CGPoint(x: frame.minX + anchor.x * frame.width, y: frame.minY + anchor.y * frame.height)
        let to = CGPoint(x: rect.minX + anchor.x * rect.width, y: rect.minY + anchor.y * rect.height)
        return CATransform3DScale(CATransform3DMakeTranslation(to.x - from.x, to.y - from.y, 0), sx, sy, 1)
    }

    /// The transform that makes `view` (at its current frame) cover `rect`, given
    /// in `source`'s coordinates.
    static func transform(of view: NSView, onto rect: NSRect, in source: NSView) -> CATransform3D? {
        guard let superview = view.superview, let layer = view.layer else { return nil }
        return transform(from: view.frame, onto: superview.convert(rect, from: source), anchor: layer.anchorPoint)
    }

    // MARK: Appear / disappear

    /// Fades `layer` in, moving it from `transform` into place (a spring), from
    /// wherever it is on screen now. Reduce Motion: fade only.
    static func appear(_ layer: CALayer, from transform: CATransform3D? = nil, duration: TimeInterval = Duration.medium,
                       delay: TimeInterval = 0, key: String = "kite.appear") {
        let current = layer.presentation()
        let opacity = current?.opacity ?? 0
        let fade = basic("opacity", duration: min(duration, Duration.short + 0.03))
        fade.fromValue = layer.animation(forKey: "kite.disappear") != nil ? opacity : 0
        fade.toValue = layer.opacity
        layer.removeAnimation(forKey: "kite.disappear")
        var animations: [CAAnimation] = [fade]
        if let transform, !reduceMotion {
            let move = spring("transform", duration: duration)
            move.fromValue = NSValue(caTransform3D: transform)
            move.toValue = NSValue(caTransform3D: layer.transform)
            animations.append(move)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = animations.map(\.duration).max() ?? duration
        if delay > 0 {
            group.beginTime = CACurrentMediaTime() + scaled(delay)
            group.fillMode = .backwards
        }
        layer.add(group, forKey: key)
    }

    /// Fades `layer` out (toward `transform`, ease-in), then runs `completion`.
    /// The layer's model opacity is 0 afterwards; `appear` brings it back. The
    /// completion also runs when the fade is cut short (an `appear` replaced it),
    /// so it must check that the thing is still meant to go away.
    static func disappear(_ layer: CALayer, to transform: CATransform3D? = nil, duration: TimeInterval = Duration.short,
                          completion: (@MainActor () -> Void)? = nil) {
        let opacity = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion.map { done in { MainActor.assumeIsolated { done() } } })
        layer.removeAnimation(forKey: "kite.appear")
        let fade = basic("opacity", duration: duration, curve: easeIn)
        fade.fromValue = opacity
        fade.toValue = 0
        var animations: [CAAnimation] = [fade]
        if let transform, !reduceMotion {
            let move = basic("transform", duration: duration, curve: easeIn)
            move.fromValue = NSValue(caTransform3D: layer.transform)
            move.toValue = NSValue(caTransform3D: transform)
            animations.append(move)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = scaled(duration)
        // The model opacity is 0 already: once the fade ends, nothing stays attached.
        layer.opacity = 0
        layer.add(group, forKey: "kite.disappear")
        CATransaction.commit()
    }

    /// Fades a view in (see `appear`): alpha 1 at once, animated from 0.
    static func appear(_ view: NSView, from transform: CATransform3D? = nil, duration: TimeInterval = Duration.medium,
                       delay: TimeInterval = 0) {
        view.wantsLayer = true
        CATransaction.withoutAnimation { view.alphaValue = 1 }
        guard let layer = view.layer else { return }
        appear(layer, from: transform, duration: duration, delay: delay)
    }

    /// Fades a view out (see `disappear`), then runs `completion` (typically
    /// removing or hiding it). Its alpha is 0 afterwards.
    static func disappear(_ view: NSView, to transform: CATransform3D? = nil, duration: TimeInterval = Duration.short,
                          completion: (@MainActor () -> Void)? = nil) {
        guard let layer = view.layer, view.window != nil else {
            view.alphaValue = 0
            completion?()
            return
        }
        CATransaction.withoutAnimation { view.alphaValue = 0 }
        disappear(layer, to: transform, duration: duration, completion: completion)
    }

    /// Removes a finished `disappear` (the view is shown again later).
    static func reset(_ view: NSView) {
        view.layer?.removeAnimation(forKey: "kite.disappear")
        view.layer?.removeAnimation(forKey: "kite.appear")
        CATransaction.withoutAnimation { view.alphaValue = 1 }
    }

    /// Zooms `view` from `rect` (in `source`'s coordinates) to where it is now:
    /// a transform-only ease-out, so the content (a web view) is laid out once,
    /// at its final size. Reduce Motion: a short fade instead.
    static func zoom(_ view: NSView, from rect: NSRect, in source: NSView, duration: TimeInterval = Duration.long) {
        guard let layer = view.layer else { return }
        guard !reduceMotion else {
            let fade = basic("opacity", duration: Duration.short)
            fade.fromValue = 0
            fade.toValue = layer.opacity
            layer.add(fade, forKey: "kite.zoom")
            return
        }
        guard let from = transform(of: view, onto: rect, in: source) else { return }
        let move = basic("transform", duration: duration)
        move.fromValue = NSValue(caTransform3D: from)
        move.toValue = NSValue(caTransform3D: layer.transform)
        layer.add(move, forKey: "kite.zoom")
    }

    /// Crossfades everything `layer` shows from its current look to the one the
    /// caller commits in this run-loop turn (subviews swapped, restyled).
    static func crossfade(_ layer: CALayer?, duration: TimeInterval = Duration.medium) {
        guard let layer else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = scaled(duration)
        transition.timingFunction = easeInOut
        layer.add(transition, forKey: "kite.crossfade")
    }
}
