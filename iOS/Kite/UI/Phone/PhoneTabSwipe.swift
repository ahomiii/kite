import UIKit

/// Swiping the address bar sideways switches tabs (Safari on iPhone): the page follows the
/// finger and the neighbour tab's snapshot slides in beside it. Past the last tab, a new
/// tab's start page slides in. Without a neighbour the page rubber-bands.
@MainActor
final class PhoneTabSwipe {
    unowned let chrome: PhoneChrome
    private var browser: BrowserViewController { chrome.browser }
    private var store: TabStore { chrome.browser.store }

    private enum Target {
        case tab(Tab)
        case newTab
    }

    private var target: Target?
    /// -1: the finger moves left (the next tab comes in from the right); +1: right.
    private var direction: CGFloat = 0
    private var incoming: UIView?
    private(set) var isActive = false
    /// The spring after the finger lifts; a new swipe finishes it at once.
    private var settle: UIViewPropertyAnimator?
    private static let gap: CGFloat = 18
    /// The screen's corner radius (the page moves as a card with the display's shape).
    private var corner: CGFloat { Design.pageCornerRadius(in: browser.view.window) }

    init(chrome: PhoneChrome) { self.chrome = chrome }

    func begin() {
        if let settle, settle.state == .active {
            settle.stopAnimation(false)
            settle.finishAnimation(at: .end)
        }
        isActive = true
        direction = 0
        target = nil
        let page = browser.pageContainer
        page.layer.cornerRadius = corner
        page.layer.cornerCurve = .continuous
        page.layer.masksToBounds = true
    }

    func update(translation x: CGFloat) {
        guard isActive else { return }
        let width = browser.view.bounds.width
        let side: CGFloat = x < 0 ? -1 : 1
        if side != direction {
            direction = side
            incoming?.removeFromSuperview()
            target = neighbour(side)
            incoming = target.map(makeIncoming)
            if let incoming { browser.view.insertSubview(incoming, aboveSubview: browser.pageContainer) }
        }
        // Rubber band when there is nothing on that side.
        let offset = target == nil ? x / (1 + abs(x) / 90) : x
        browser.pageContainer.transform = CGAffineTransform(translationX: offset, y: 0)
        incoming?.frame.origin.x = offset - direction * (width + Self.gap)
        chrome.pill.swipeOffset = offset * 0.6
    }

    func end(translation x: CGFloat, velocity: CGFloat, cancelled: Bool) {
        guard isActive else { return }
        let width = browser.view.bounds.width
        // Where the page would come to rest: past a third of the width switches.
        let projected = x + velocity * 0.2
        let flick = abs(velocity) > 500 && (velocity < 0 ? -1 : 1) == direction
        let commit = !cancelled && target != nil && (x < 0 ? -1 : 1) == direction && (abs(projected) > width * 0.33 || flick)
        let page = browser.pageContainer
        let incoming = self.incoming
        let target = self.target
        self.incoming = nil
        let distance = width + Self.gap
        let remaining = commit ? distance - abs(x) : abs(x)
        let springVelocity = min(abs(velocity) / max(remaining, 1), 10)
        let settle = Design.springAnimator(Design.swipeSpring, velocity: CGVector(dx: springVelocity, dy: springVelocity))
        self.settle = settle
        settle.addAnimations {
            if commit {
                page.transform = CGAffineTransform(translationX: self.direction * distance, y: 0)
                incoming?.frame.origin.x = 0
            } else {
                page.transform = .identity
                incoming?.frame.origin.x = -self.direction * distance
            }
            self.chrome.pill.swipeOffset = 0
            self.chrome.pill.layoutIfNeeded()
        }
        settle.addCompletion { _ in
            self.settle = nil
            page.transform = .identity
            page.layer.cornerRadius = 0
            page.layer.masksToBounds = false
            self.isActive = false
            guard commit, let target else {
                incoming?.removeFromSuperview()
                self.chrome.swipeDidFinish()
                return
            }
            incoming?.layer.cornerRadius = 0
            self.switchTo(target, cover: incoming)
            self.chrome.swipeDidFinish()
        }
        settle.startAnimation()
    }

    /// The chrome is being replaced mid-swipe (a fold, a rotation): the page goes back
    /// where it was, square, and the neighbour's snapshot leaves with the chrome.
    func cancel() {
        if let settle, settle.state == .active {
            settle.stopAnimation(false)
            settle.finishAnimation(at: .end)
        }
        guard isActive else { return }
        isActive = false
        incoming?.removeFromSuperview()
        incoming = nil
        target = nil
        let page = browser.pageContainer
        page.transform = .identity
        page.layer.cornerRadius = 0
        page.layer.masksToBounds = false
        chrome.pill.swipeOffset = 0
    }

    // MARK: Targets

    private func neighbour(_ side: CGFloat) -> Target? {
        let tabs = store.visibleTabs
        guard let current = store.selected, let index = tabs.firstIndex(where: { $0 === current }) else { return nil }
        if side < 0 {
            if index + 1 < tabs.count { return .tab(tabs[index + 1]) }
            // Past the last tab: a new tab (not from an empty new tab).
            return current.isBlank && !current.hasWebView ? nil : .newTab
        }
        return index > 0 ? .tab(tabs[index - 1]) : nil
    }

    private func switchTo(_ target: Target, cover: UIView?) {
        switch target {
        case .tab(let tab):
            let hadWebView = tab.hasWebView
            store.select(tab)
            guard let cover else { return }
            // Keep the snapshot over the page until WebKit has drawn it.
            if let webView = tab.webView, hadWebView {
                WebKitPrivate.doAfterNextPresentationUpdate(webView) { Self.fade(cover, delay: 0) }
            } else {
                Self.fade(cover, delay: tab.isBlank ? 0 : 0.45)
            }
        case .newTab:
            store.open(nil)
            if let cover { Self.fade(cover, delay: 0) }
        }
    }

    private static func fade(_ view: UIView, delay: TimeInterval) {
        UIView.animate(withDuration: 0.18, delay: delay, options: [.allowUserInteraction]) { view.alpha = 0 } completion: { _ in
            view.removeFromSuperview()
        }
    }

    /// What slides in: the tab's snapshot, or a placeholder (start page, site tile).
    private func makeIncoming(_ target: Target) -> UIView {
        let bounds = browser.view.bounds
        let view = UIView(frame: bounds)
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        view.layer.cornerRadius = corner
        view.layer.cornerCurve = .continuous
        view.backgroundColor = Design.pageBackground
        switch target {
        case .tab(let tab) where !tab.isBlank:
            if let snapshot = tab.snapshot {
                let image = UIImageView(image: snapshot)
                image.contentMode = .scaleAspectFill
                let height = bounds.width * snapshot.size.height / max(snapshot.size.width, 1)
                image.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(height, bounds.height))
                view.addSubview(image)
            } else {
                let icon = SiteIconView()
                icon.configure(url: tab.url, title: tab.title)
                icon.frame = CGRect(x: (bounds.width - 64) / 2, y: bounds.height * 0.4 - 32, width: 64, height: 64)
                view.addSubview(icon)
            }
        default:
            let isPrivate: Bool
            if case .tab(let tab) = target { isPrivate = tab.isPrivate } else { isPrivate = store.isPrivate }
            let gradient = CAGradientLayer()
            gradient.frame = bounds
            gradient.colors = isPrivate
                ? [Design.rgb(0x24252F).cgColor, Design.rgb(0x111218).cgColor]
                : [Design.backdropTop.resolvedColor(with: view.traitCollection).cgColor,
                   Design.backdropBottom.resolvedColor(with: view.traitCollection).cgColor]
            view.layer.addSublayer(gradient)
            let mark = UIImageView(image: StartPageMark.image(size: 30))
            mark.tintColor = isPrivate ? Design.privateAccent : Design.accent
            mark.frame = CGRect(x: (bounds.width - 30) / 2 - 28, y: browser.view.safeAreaInsets.top + 28, width: 30, height: 30)
            view.addSubview(mark)
        }
        return view
    }
}
