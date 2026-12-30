import AppKit
import QuartzCore
import WebKit

// macOS 13 Ventura support. Every helper here calls the macOS 14+ API unchanged on
// macOS 14 and later; only Ventura takes the other branch. Ventura's WebKit (from
// Safari 17 or 18) already has most of these calls, they are only declared for
// macOS 14 in the SDK, so Ventura reaches them through the Objective-C runtime and
// behaves the same; where WebKit or AppKit really lacks something, the fallback
// does the closest equivalent.

extension NSApplication {
    /// `activate()` (macOS 14). Ventura has no cooperative activation:
    /// `activate(ignoringOtherApps:)` brings Kite to the front the same way.
    func activateKite() {
        if #available(macOS 14, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

extension NSMenuItem {
    /// `NSMenuItem.kiteSectionHeader(title:)` (macOS 14). Ventura: a disabled item in the
    /// header's small bold secondary-colored type.
    static func kiteSectionHeader(title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return .sectionHeader(title: title) }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return item
    }
}

/// `WKPreferences.InactiveSchedulingPolicy` (macOS 14), by raw value.
enum HiddenPagePolicy: Int {
    case suspend = 0, throttle = 1, none = 2
}

extension WKPreferences {
    /// `inactiveSchedulingPolicy` (macOS 14): what a hidden web view's process does.
    /// Ventura: the same property when its WebKit has it (Safari 17+), else WebKit's
    /// own hidden-page throttling, which is what `.throttle` asks for.
    var hiddenPagePolicy: HiddenPagePolicy {
        get {
            if #available(macOS 14, *) { return HiddenPagePolicy(rawValue: inactiveSchedulingPolicy.rawValue) ?? .suspend }
            guard responds(to: NSSelectorFromString("inactiveSchedulingPolicy")),
                  let raw = value(forKey: "inactiveSchedulingPolicy") as? Int else { return .throttle }
            return HiddenPagePolicy(rawValue: raw) ?? .throttle
        }
        set {
            if #available(macOS 14, *) {
                if let policy = InactiveSchedulingPolicy(rawValue: newValue.rawValue) { inactiveSchedulingPolicy = policy }
                return
            }
            guard responds(to: NSSelectorFromString("setInactiveSchedulingPolicy:")) else { return }
            setValue(newValue.rawValue, forKey: "inactiveSchedulingPolicy")
        }
    }
}

extension WKWebsiteDataStore {
    /// `WKWebsiteDataStore(forIdentifier:)` (macOS 14): a persistent store of its own.
    /// Ventura: the same call in its WebKit (Safari 17+). A WebKit without it can't
    /// keep a second persistent store, so that profile's data lasts for the session.
    static func kiteStore(forIdentifier identifier: UUID) -> WKWebsiteDataStore {
        if #available(macOS 14, *) { return WKWebsiteDataStore(forIdentifier: identifier) }
        let selector = NSSelectorFromString("dataStoreForIdentifier:")
        if responds(to: selector), let method = method(for: selector) {
            typealias Make = @convention(c) (AnyClass, Selector, NSUUID) -> WKWebsiteDataStore?
            if let store = unsafeBitCast(method, to: Make.self)(self, selector, identifier as NSUUID) { return store }
        }
        return .nonPersistent()
    }

    /// `WKWebsiteDataStore.remove(forIdentifier:completionHandler:)` (macOS 14).
    static func kiteRemoveStore(forIdentifier identifier: UUID, completion: @escaping @MainActor (Error?) -> Void) {
        if #available(macOS 14, *) {
            remove(forIdentifier: identifier) { error in MainActor.assumeIsolated { completion(error) } }
            return
        }
        let selector = NSSelectorFromString("removeDataStoreForIdentifier:completionHandler:")
        guard responds(to: selector), let method = method(for: selector) else {
            completion(nil)
            return
        }
        typealias Remove = @convention(c) (AnyClass, Selector, NSUUID, @escaping @convention(block) (NSError?) -> Void) -> Void
        unsafeBitCast(method, to: Remove.self)(self, selector, identifier as NSUUID) { error in
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(error) } }
        }
    }
}

extension CASpringAnimation {
    /// `CASpringAnimation(perceptualDuration:bounce:)` (macOS 14). Ventura: the same
    /// spring from its formula (mass 1, stiffness (2π/d)², damping 4π(1−bounce)/d,
    /// or 4π/(d(1+bounce)) below zero), checked equal to the macOS 14+ initializer.
    static func kite(perceptualDuration duration: TimeInterval, bounce: CGFloat) -> CASpringAnimation {
        if #available(macOS 14, *) { return CASpringAnimation(perceptualDuration: duration, bounce: bounce) }
        let spring = CASpringAnimation()
        let d = max(duration, 0.001)
        spring.mass = 1
        spring.stiffness = pow(2 * .pi / d, 2)
        spring.damping = bounce >= 0 ? 4 * .pi * (1 - bounce) / d : 4 * .pi / (d * (1 + bounce))
        spring.initialVelocity = 0
        return spring
    }
}

/// A main-thread callback once per display refresh: `NSView.displayLink(target:selector:)`
/// (macOS 14) or, on Ventura, a CVDisplayLink on the view's screen.
@MainActor
final class DisplayTicker: NSObject {
    /// What the CVDisplayLink thread holds: a weak reference, so a frame that fires
    /// after the ticker is gone does nothing. Lives as long as the link's callback can.
    private final class Box: @unchecked Sendable { weak var ticker: DisplayTicker? }

    private let tick: @MainActor () -> Void
    private var link: AnyObject?
    private var cvLink: CVDisplayLink?

    init(view: NSView, tick: @escaping @MainActor () -> Void) {
        self.tick = tick
        super.init()
        if #available(macOS 14, *) {
            let link = view.displayLink(target: self, selector: #selector(fire))
            link.add(to: .main, forMode: .common)
            self.link = link
            return
        }
        var created: CVDisplayLink?
        let display = (view.window?.screen ?? NSScreen.main)?
            .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        if let display { CVDisplayLinkCreateWithCGDisplay(display, &created) } else { CVDisplayLinkCreateWithActiveCGDisplays(&created) }
        guard let created else { return }
        let box = Box()
        box.ticker = self
        CVDisplayLinkSetOutputCallback(created, { _, _, _, _, _, context in
            guard let context else { return kCVReturnSuccess }
            let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let ticker = box.ticker, ticker.cvLink != nil else { return }
                    ticker.tick()
                }
            }
            return kCVReturnSuccess
        }, Unmanaged.passRetained(box).toOpaque())   // a few bytes, kept for any late frame
        cvLink = created
        CVDisplayLinkStart(created)
    }

    @objc private func fire() { tick() }

    func invalidate() {
        if #available(macOS 14, *) { (link as? CADisplayLink)?.invalidate() }
        link = nil
        if let cvLink { CVDisplayLinkStop(cvLink) }
        cvLink = nil
    }
}
