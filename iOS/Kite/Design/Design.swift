import UIKit

/// Kite's own look on iPhone and iPad. Layout follows Safari (bottom address bar on
/// iPhone, compact tab bar on iPad, tab overview grid, start page); color, type, shape
/// and the mark are Kite's: the indigo accent of Kite's pages, the icon's cool
/// white → slate gradient, rounded continuous corners, SF Pro.
@MainActor
enum Design {
    static func dynamic(_ light: UIColor, _ dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }

    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    // MARK: Color

    /// Kite indigo (kite.css `--leo-interactive`): links, toggles, the progress bar, focus.
    static let accent = dynamic(rgb(0x434FCF), rgb(0x7C82FF))
    static let onAccent = UIColor.white
    /// Private browsing: the chrome turns deep slate, the accent violet.
    static let privateAccent = rgb(0xA78BFA)
    static let privateChrome = rgb(0x1B1C24)

    /// The icon's background gradient: page / start page backdrop.
    static let backdropTop = dynamic(rgb(0xFFFFFF), rgb(0x30333F))
    static let backdropBottom = dynamic(rgb(0xE8ECF4), rgb(0x15161C))
    /// Behind web content while it loads (never a white flash in dark mode).
    static let pageBackground = dynamic(rgb(0xFAFAFB), rgb(0x15161C))

    static let textPrimary = UIColor.label
    static let textSecondary = UIColor.secondaryLabel
    static let textTertiary = UIColor.tertiaryLabel
    /// Address field fill (on glass).
    static let fieldFill = dynamic(rgb(0x767680, 0.12), rgb(0x767680, 0.24))
    static let hairline = dynamic(rgb(0x000000, 0.08), rgb(0xFFFFFF, 0.10))
    static let tileFill = dynamic(rgb(0xFFFFFF), rgb(0x24262E))
    static let tileStroke = dynamic(rgb(0x000000, 0.06), rgb(0xFFFFFF, 0.08))
    /// "Blocked" figures (privacy report, the shield badge).
    static let shield = dynamic(rgb(0x2E9E6B), rgb(0x4CD497))

    // MARK: Shape and type

    static let cornerRadius: CGFloat = 14
    static let fieldRadius: CGFloat = 12
    static let tileRadius: CGFloat = 18
    static let barHeightPhone: CGFloat = 52
    static let barHeightPad: CGFloat = 50

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> UIFont {
        let size = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    static func rounded(_ size: CGFloat, weight: UIFont.Weight = .semibold) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }

    static func symbol(_ name: String, size: CGFloat = 17, weight: UIImage.SymbolWeight = .regular) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
    }

    /// Glass material for bars and floating controls: Liquid Glass on iOS 26+, a
    /// system blur before.
    static func glassView(cornerRadius: CGFloat = 0, interactive: Bool = false) -> UIVisualEffectView {
        let view: UIVisualEffectView
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = interactive
            view = UIVisualEffectView(effect: glass)
        } else {
            view = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        }
        view.layer.cornerRadius = cornerRadius
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = cornerRadius > 0
        return view
    }

    // MARK: Start page

    /// The landscape picture's night sky (the Mac's new tab page until its picture decodes).
    static let startPageNightSky = rgb(0x2C3768)
    /// The Mac's top-site glass, rgb(217, 217, 222) (alpha set where it is used).
    static let startPageGlass = rgb(0xD9D9DE)
    /// The Mac's fallback globe in a tile without an icon.
    static let startPageGlobe = rgb(0x5E5E62, 0.6)
    static let startPagePlainTileHover = dynamic(rgb(0xF4F5F9), rgb(0x2C2E38))
    /// The private start page: Kite's private slate with a trace of violet at the top.
    static let startPagePrivateTop = rgb(0x24222F)
    static let startPagePrivateBottom = rgb(0x111218)
}

// MARK: iPad chrome

extension Design {
    /// The tab bar's track (the selected tab is raised out of it).
    static let padTabTrack = dynamic(rgb(0x767680, 0.11), rgb(0x767680, 0.22))
    /// A tab under the pointer.
    static let padTabHover = dynamic(rgb(0xFFFFFF, 0.55), rgb(0xFFFFFF, 0.07))
    /// Under the open suggestions panel's glass, so results read over any page.
    static let padPanel = dynamic(rgb(0xFFFFFF, 0.86), rgb(0x24262E, 0.88))
    /// The save banner's surface and its gray button: legible over any page.
    static let bannerSurface = dynamic(rgb(0xFFFFFF, 0.86), rgb(0x24262E, 0.9))
    static let bannerButtonFill = dynamic(rgb(0x767680, 0.14), rgb(0x767680, 0.3))
}

// MARK: iPhone chrome (Safari 26's metrics, measured on an iPhone 17 Pro)

extension Design {
    /// The bottom bar's round buttons and pill.
    static let phoneBarHeight: CGFloat = 48
    /// Between the back button, the pill and the tabs button.
    static let phoneBarSpacing: CGFloat = 8
    /// The bar collapsed to the site's name while scrolling.
    static let phoneCollapsedHeight: CGFloat = 32
    /// The top layout's pill.
    static let phoneTopPillHeight: CGFloat = 46
    /// Wide windows (the iPhone Duo's inner display): the bar and the editing field stop
    /// growing here, centered.
    static let phoneBarMaxWidth: CGFloat = 560
    static let phoneEditingMaxWidth: CGFloat = 640
    /// Suggestions and other lists on wide windows.
    static let phoneListMaxWidth: CGFloat = 640
}

// MARK: Motion (the iPhone chrome's springs: critically damped, Safari's quick response)

extension Design {
    /// The bar collapsing / expanding, editing starting and ending.
    static let barSpring: TimeInterval = 0.36
    /// A tab swipe settling after the finger lifts.
    static let swipeSpring: TimeInterval = 0.34
    /// The page zooming into its card in the tab overview and back.
    static let zoomSpring: TimeInterval = 0.44
    /// A card swiped away or springing back.
    static let cardSpring: TimeInterval = 0.3

    /// A spring with no bounce that starts from what is on screen and keeps touches.
    static func spring(_ duration: TimeInterval, velocity: CGFloat = 0, animations: @escaping () -> Void,
                       completion: ((Bool) -> Void)? = nil) {
        UIView.animate(springDuration: duration, bounce: 0, initialSpringVelocity: velocity, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: animations, completion: completion)
    }

    /// The page's corner radius while it moves as a card (the tab overview's zoom, the tab
    /// swipe): the display's own (UIScreen's `_displayCornerRadius`; 55 pt on an iPhone 15
    /// Pro Max, 62 on a 17 Pro), so a page leaving the edges keeps the screen's exact shape
    /// and lands back on it without a jump. A window smaller than its screen (iPad split
    /// view, Stage Manager) or a square-cornered screen: the old estimate.
    static func pageCornerRadius(in window: UIWindow?) -> CGFloat {
        guard let window else { return 0 }
        let screen = window.screen
        let fills = abs(window.bounds.width - screen.bounds.width) < 1 && abs(window.bounds.height - screen.bounds.height) < 1
        let selector = NSSelectorFromString("_displayCornerRadius")
        if fills, screen.responds(to: selector), let radius = screen.value(forKey: "_displayCornerRadius") as? CGFloat, radius > 0 {
            return radius
        }
        return window.safeAreaInsets.bottom > 0 ? min(38, window.bounds.width / 10) : 0
    }

    /// Core Animation animations of Kite's own (layer pops and fades) ask for the display's
    /// full rate on ProMotion screens (80 to 120 Hz, 120 preferred), as UIKit's animations
    /// get; without a range the system may run them at 60.
    static func highFrameRate<T: CAAnimation>(_ animation: T) -> T {
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        return animation
    }

    /// A property animator for the same spring (interruptible, scrubbable).
    static func springAnimator(_ duration: TimeInterval, velocity: CGVector = .zero) -> UIViewPropertyAnimator {
        let timing = UISpringTimingParameters(duration: duration, bounce: 0, initialVelocity: velocity)
        return UIViewPropertyAnimator(duration: duration, timingParameters: timing)
    }
}
