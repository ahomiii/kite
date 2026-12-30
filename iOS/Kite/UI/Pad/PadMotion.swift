import UIKit

/// The iPad chrome's animations: critically damped springs with Safari's response
/// (UIKit's spring API, so an animation started while another runs continues from what
/// is on screen), and Reduce Motion: no movement, a short fade or nothing.
@MainActor
enum PadMotion {
    /// Layout changes in the bars: tabs opening, closing, widening; the tab bar showing.
    static let layout: TimeInterval = 0.32
    /// The sidebar sliding in and out with the page.
    static let sidebar: TimeInterval = 0.42
    /// The address field growing into the suggestions panel and back.
    static let field: TimeInterval = 0.34
    /// Small state changes (hover, close button, forward button showing).
    static let quick: TimeInterval = 0.2

    static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    /// Runs `changes` in a spring of `duration` (no bounce), or at once when `animated` is
    /// false or the view is off screen. Reduce Motion: a short ease instead (sizes still
    /// settle, nothing slides or scales).
    static func animate(_ duration: TimeInterval, animated: Bool = true, in view: UIView? = nil,
                        _ changes: @escaping () -> Void, completion: ((Bool) -> Void)? = nil) {
        guard animated, view?.window != nil || view == nil, UIView.areAnimationsEnabled else {
            changes()
            completion?(true)
            return
        }
        let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        if reduced {
            UIView.animate(withDuration: 0.18, delay: 0, options: options.union(.curveEaseInOut), animations: changes, completion: completion)
        } else {
            UIView.animate(springDuration: duration, bounce: 0, initialSpringVelocity: 0, delay: 0, options: options,
                           animations: changes, completion: completion)
        }
    }

    /// The transform a view appears from (and leaves to): slightly smaller, or none with
    /// Reduce Motion.
    static func entering(scale: CGFloat = 0.94) -> CGAffineTransform {
        reduced ? .identity : CGAffineTransform(scaleX: scale, y: scale)
    }
}
