import UIKit

/// Folding or unfolding an iPhone Duo moves the window to the other display without a size
/// transition. The keyboard goes, and a sheet adapting between its form and page styles can
/// take the focus with it: the text field being typed in (History search, the sign-in
/// prompt, a field in a sheet) is left without it, though it keeps its text. A field that
/// lost the focus within a moment of such a resize (either order) gets it back once the
/// window has settled on the new display.
///
/// The address field is the chrome's (`BrowserViewController.installChrome` moves it with
/// what was typed) and WebKit's find bar has its own way back (`restoreFind`); fields in
/// web pages are WebKit's.
@MainActor
final class FoldFocus {
    /// How close the focus loss and the resize must be, in either order.
    static let interval: TimeInterval = 1
    /// How long the window gets to settle before the field takes the focus back.
    static let settle: TimeInterval = 0.4

    private weak var root: UIView?
    private let isExcluded: (UIView) -> Bool
    private weak var lost: UIView?
    private var lostTime = Date.distantPast
    private var lastResize = Date.distantPast
    private var observers: [NSObjectProtocol] = []

    /// `root`: the window's root view (sheets and alerts are presented in the same window).
    init(root: UIView, excluding isExcluded: @escaping (UIView) -> Bool) {
        self.root = root
        self.isExcluded = isExcluded
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let field = note.object as? UIView
                MainActor.assumeIsolated { self?.ended(field) }
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The window changed size without a transition (a fold): the field typed in now keeps the focus.
    func windowResized() {
        lastResize = Date()
        if let field = Self.focusedTextInput(in: root?.window), !isExcluded(field) {
            restore(field)
        } else if let lost, Date().timeIntervalSince(lostTime) < Self.interval {
            restore(lost)
        }
    }

    private func ended(_ field: UIView?) {
        guard let field, let window = root?.window, field.window === window, !isExcluded(field) else { return }
        lost = field
        lostTime = Date()
        if Date().timeIntervalSince(lastResize) < Self.interval { restore(field) }
    }

    private func restore(_ field: UIView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self, weak field] in
            guard let self, let field, let window = field.window, window === self.root?.window,
                  !field.isFirstResponder, !self.isExcluded(field), Self.focusedTextInput(in: window) == nil,
                  !field.isHidden, field.isUserInteractionEnabled else { return }
            // A sheet or alert on its way out (closed meanwhile) keeps its field closed.
            var responder: UIResponder? = field
            while let current = responder {
                if let controller = current as? UIViewController, controller.isBeingDismissed { return }
                responder = current.next
            }
            if self.lost === field { self.lost = nil }
            field.becomeFirstResponder()
        }
    }

    /// The text field or text view that has the focus in `window` (sheets and alerts included).
    static func focusedTextInput(in window: UIWindow?) -> UIView? {
        guard let window else { return nil }
        func find(_ view: UIView) -> UIView? {
            if view.isFirstResponder, view is UITextField || view is UITextView { return view }
            for subview in view.subviews { if let found = find(subview) { return found } }
            return nil
        }
        return find(window)
    }
}
