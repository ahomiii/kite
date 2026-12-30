import AppKit

/// Arc's measurements, in points from the window's top-left. Measured on
/// Arc 1.174.3 at 1280×800 (docs/arc-ui-spec.md, "Measured on a live Arc").
enum ArcMetrics {
    static let defaultSidebarWidth: CGFloat = 228
    static let minSidebarWidth: CGFloat = 160
    static let maxSidebarWidth: CGFloat = 400
    /// Dragging the edge narrower than this hides the sidebar.
    static let collapseWidth: CGFloat = 110
    /// Sidebar items span x 8 … width − 8.
    static let padding: CGFloat = 8
    /// The page card: 10 pt from the window's top, right and bottom edges.
    static let cardInset: CGFloat = 10
    static let hiddenCardInset: CGFloat = 8
    /// Card corners: 6 pt, continuous (fitted to Arc's anti-aliased edge).
    static let cardRadius: CGFloat = 6
    /// Pill, favorite tiles, tab rows: 12 pt continuous corners.
    static let itemRadius: CGFloat = 12
    static let navCenterY: CGFloat = 24
    /// Centre of the first traffic light; the system spaces the others.
    static let trafficLightX: CGFloat = 20
    static let pillTop: CGFloat = 46
    static let pillHeight: CGFloat = 36
    static let tileHeight: CGFloat = 47
    static let tileSpacing: CGFloat = 8
    static let rowHeight: CGFloat = 36
    static let rowPitch: CGFloat = 41
    static let bottomBarHeight: CGFloat = 36
    /// Bottom bar icons are centred 25 pt above the window's bottom edge.
    static let bottomInset: CGFloat = 7
    static let maxFavorites = 12
    /// ⌘S: the sidebar and the card glide on a soft, quick ease-out (no bounce:
    /// the page card resizes with it). Kite keeps transitions ≤ ~0.2 s.
    static let animation: TimeInterval = 0.2
    @MainActor static var sidebarCurve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1) }
}

// MARK: - Colors

extension NSColor {
    /// sRGB from 0xRRGGBB.
    convenience init(arcHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// Light/dark pair resolved against the drawing appearance.
    static func arcDynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// The same, with another pair over the colorful sidebar's glass.
    static func arcDynamic(_ light: NSColor, _ dark: NSColor, onGlass glass: (light: NSColor, dark: NSColor)) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]) {
            case .vibrantLight: glass.light
            case .vibrantDark: glass.dark
            case .darkAqua: dark
            default: light
            }
        }
    }
}

extension NSAppearance {
    var arcIsDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    /// Over the colorful sidebar's glass (`ArcPalette.appearance(dark:)`).
    var arcIsOnGlass: Bool {
        let name = bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return name == .vibrantLight || name == .vibrantDark
    }
}

/// Arc's named color tokens ([A] in the spec): light / dark.
enum ArcColor {
    private static func rgba(_ hex: UInt32, _ alpha: CGFloat) -> NSColor { NSColor(arcHex: hex, alpha: alpha) }
    private static func pair(_ light: NSColor, _ dark: NSColor) -> NSColor { .arcDynamic(light, dark) }
    /// Ink, with the opacities it needs on the colorful glass: at least 4.5:1 on the darkest and
    /// the lightest ground `ArcGlassMap` lets through.
    private static func ink(_ light: NSColor, _ dark: NSColor, onGlass: (CGFloat, CGFloat)) -> NSColor {
        .arcDynamic(light, dark, onGlass: (rgba(0x000000, onGlass.0), rgba(0xFFFFFF, onGlass.1)))
    }

    static let itemBackground = pair(rgba(0x0E0F10, 0.05), rgba(0xFAFBFF, 0.10))
    static let itemHovered = pair(rgba(0x0E0F10, 0.10), rgba(0xFAFBFF, 0.15))
    static let itemPressed = pair(rgba(0x0E0F10, 0.065), rgba(0xFAFBFF, 0.065))
    static let tabCurrent = NSColor.arcDynamic(rgba(0xFFFFFF, 0.85), rgba(0xFAFBFF, 0.20),
                                               onGlass: (rgba(0xFFFFFF, 0.72), rgba(0xFFFFFF, 0.17)))
    static let tabShadow = pair(rgba(0x000000, 0.20), rgba(0x000000, 0))
    static let tabContentVisible = pair(rgba(0xFFFFFF, 0.70), rgba(0xFAFBFF, 0.15))
    static let tabMultiSelected = pair(rgba(0x000000, 0.10), rgba(0xFAFBFF, 0.10))
    static let separator = pair(rgba(0x000000, 0.15), rgba(0xFFFFFF, 0.15))
    /// Space title (Arc measured black 56% / white 55%; a little stronger for 4.5:1 on the space grounds).
    static let sidebarForeground = ink(rgba(0x000000, 0.6), rgba(0xFFFFFF, 0.58), onGlass: (0.86, 0.88))
    static let sidebarForegroundDarker = ink(rgba(0x000000, 0.50), rgba(0xFFFFFF, 0.50), onGlass: (0.84, 0.86))
    static let slash = ink(rgba(0x000000, 0.34), rgba(0xFFFFFF, 0.34), onGlass: (0.48, 0.52))
    /// Tab titles: Arc draws the selected and the other rows in the same ink.
    static let titleSelected = ink(rgba(0x0E0F10, 0.90), rgba(0xFFFFFF, 0.86), onGlass: (0.94, 0.96))
    static let title = titleSelected
    static let muted = ink(rgba(0x000000, 0.58), rgba(0xFFFFFF, 0.58), onGlass: (0.86, 0.88))
    /// "+ New Tab" label (the glyph uses `muted`): at least 4.5:1 on the plain and the space grounds.
    static let newTabText = ink(rgba(0x000000, 0.62), rgba(0xFFFFFF, 0.6), onGlass: (0.86, 0.88))
    static let navIcon = ink(rgba(0x000000, 0.62), rgba(0xFFFFFF, 0.65), onGlass: (0.86, 0.88))
    static let navIconDisabled = ink(rgba(0x000000, 0.25), rgba(0xFFFFFF, 0.28), onGlass: (0.32, 0.36))
    /// The address pill is the same well as a favorite tile.
    static let pillFill = itemBackground
    static let pillHovered = itemHovered
    static let pillText = ink(rgba(0x000000, 0.58), rgba(0xFFFFFF, 0.65), onGlass: (0.88, 0.90))
    static let loading = pair(NSColor(arcHex: 0x0C50FF), NSColor(arcHex: 0x2AB6F6))
    static let insecure = pair(NSColor(arcHex: 0xF53714), NSColor(arcHex: 0xF25E6B))
    static let dragHint = pair(rgba(0x000000, 0.20), rgba(0xFFFFFF, 0.20))
    /// Inside of the folder glyph.
    static let folderFill = pair(rgba(0xFFFFFF, 0.55), rgba(0xFFFFFF, 0.22))
    // Private windows (Arc's incognito palette, measured): brighter pill, quieter
    // selection, lavender titles, dimmed icons.
    static let privatePill = NSColor(white: 1, alpha: 0.15)
    static let privatePillHovered = NSColor(white: 1, alpha: 0.20)
    static let privateTabCurrent = NSColor(white: 1, alpha: 0.10)
    static let privateTitle = NSColor(srgbRed: 0xDE / 255.0, green: 0xDF / 255.0, blue: 0xFD / 255.0, alpha: 1)
    static let privateNavIcon = NSColor(white: 1, alpha: 0.30)

    /// The page card with no page in it: the chrome seen through white 10%.
    static let emptyCard = NSColor(white: 1, alpha: 0.10)

    // Command bar
    /// ⌘T bar and the expanded address: white, or a graphite lifted off the black chrome.
    static let popoverBackground = pair(NSColor(arcHex: 0xFFFFFF), NSColor(arcHex: 0x1C1C1C))
    static let popoverShadow = pair(rgba(0x151C32, 0.30), rgba(0x000000, 0.80))
    static let scrimBorder = pair(rgba(0x000000, 0.10), rgba(0xFFFFFF, 0.20))
    static let barTextPrimary = pair(rgba(0x000000, 0.80), rgba(0xFFFFFF, 0.80))
    static let barTextSecondary = pair(rgba(0x000000, 0.33), rgba(0xFFFFFF, 0.33))
    static let barPlaceholder = pair(rgba(0x000000, 0.30), rgba(0xFFFFFF, 0.30))
    static let barRowSelected = pair(rgba(0x000000, 0.05), rgba(0xFFFFFF, 0.07))
    static let barHairline = pair(rgba(0x000000, 0.10), rgba(0xFFFFFF, 0.10))
    static let hintPill = pair(rgba(0xFFFFFF, 1), rgba(0xFFFFFF, 0.10))
    static let hintPillText = pair(NSColor(arcHex: 0x458AFF), rgba(0xFAFBFF, 0.55))
    static let scrim = pair(rgba(0x000000, 0.12), rgba(0x000000, 0.30))
    /// Selected command-bar row (white text): graphite in light mode, a white wash in dark.
    static let barSelection = pair(NSColor(arcHex: 0x4D4D4D), rgba(0xFFFFFF, 0.18))
    /// …and in private windows (measured #4349D0).
    static let barSelectionPrivate = NSColor(arcHex: 0x4349D0)
}

// MARK: - Sidebar color

/// Settings ▸ Vertical sidebar ▸ Sidebar color.
enum ArcSidebarColor: String, CaseIterable {
    /// White or black, no tint.
    case neutral
    /// The colorful sidebar: the page's own edge, mirrored and blurred (`ArcPageInk`).
    case page
    /// The space's color (`SpaceColor`) tints the sidebar and the window around the page.
    case space

    static let key = "arcSidebarColor"

    var title: String {
        switch self {
        case .neutral: "Black and white"
        case .page: "Page colors"
        case .space: "Space colors"
        }
    }

    /// The value for a Vertical layout set up before this setting: the old switch on was the page's
    /// colors; off already tinted the window with the space's color.
    static func migrated(colorful: Bool) -> ArcSidebarColor { colorful ? .page : .space }
}

// MARK: - Palette

/// The Vertical layout's chrome color: one flat surface behind the sidebar, the page
/// card and the bottom bar (the floating panels match it): white behind a light page,
/// black behind a dark one (`ArcPageTone`), else after the color mode (Settings ▸
/// Appearance ▸ Color mode), tinted with the space's color (`SpaceColor`). The colorful
/// sidebar mirrors the page instead.
struct ArcPalette: Equatable {
    var background: NSColor
    /// The sidebar needs light ink (dark background).
    var isDark: Bool
    /// Selected favorite ring, split preview and pane focus ring.
    var accent: NSColor
    /// Tab and folder titles (nil: the neutral ink tokens).
    var titleInk: NSColor?
    /// Colorful sidebar: the color map and the ink of each part (nil: the flat `background`).
    var glass: ArcGlassRead? = nil
    /// The page's edge as the glass shows it, top to bottom of the card: the window's margins,
    /// and the sidebar's ground where the page is not mirrored (split view, the ⌘S slide).
    var edge: [NSColor] = []

    static let light = ArcPalette(background: NSColor(arcHex: 0xF6F6F7), isDark: false, accent: NSColor(white: 0, alpha: 0.16))
    static let dark = ArcPalette(background: NSColor(arcHex: 0x0A0A0A), isDark: true, accent: NSColor(white: 1, alpha: 0.35))

    static func make(dark: Bool) -> ArcPalette { dark ? .dark : .light }

    /// The same chrome on the space color's ground (gray: unchanged).
    func colored(_ color: SpaceColor) -> ArcPalette {
        guard !color.isNeutral, glass == nil else { return self }
        var palette = self
        palette.background = color.ground(dark: isDark)
        return palette
    }

    /// "Force dark mode" with the flat chrome.
    static let darkWebsite = ArcPalette(background: NSColor(arcHex: 0x16171A), isDark: true, accent: dark.accent)

    /// `rows`: the page's edge, as blurred as the glass shows it.
    static func colorful(_ rows: [ArcRGB], _ read: ArcGlassRead) -> ArcPalette {
        // The floating panels cover other content and take one color: the side most of the page is on.
        let side = read.darkRows.isEmpty ? rows : zip(rows, read.darkRows).filter { $0.1 == read.isDark }.map(\.0)
        let whole: ArcGlassMap = read.isDark ? .dark : .light
        return ArcPalette(background: whole(.average(side.isEmpty ? rows : side)).color, isDark: read.isDark,
                          accent: make(dark: read.isDark).accent, glass: read, edge: rows.map { read.map($0).color })
    }

    /// The appearance of chrome with light or dark ink. Over the colorful glass the ink is
    /// stronger (`NSColor.arcDynamic`'s `onGlass` pair): the vibrant names only tell the two apart.
    func appearance(dark: Bool) -> NSAppearance? {
        NSAppearance(named: glass == nil ? (dark ? .darkAqua : .aqua) : dark ? .vibrantDark : .vibrantLight)
    }

    /// Private windows: Arc's incognito look (flat near-black, lavender titles).
    static let incognito = ArcPalette(background: NSColor(arcHex: 0x0E0F13), isDark: true,
                                      accent: NSColor(white: 1, alpha: 0.35), titleInk: ArcColor.privateTitle)
}

extension Notification.Name {
    static let arcAppearanceChanged = Notification.Name("KiteArcAppearanceChanged")
}

/// Arc's Light / Dark / Auto switch (space editor; Settings ▸ Color mode sets it too), for Arc windows only.
enum ArcAppearanceMode: String {
    case light, dark, auto

    static var current: ArcAppearanceMode {
        get { ArcAppearanceMode(rawValue: UserDefaults.standard.string(forKey: "arcAppearance") ?? "") ?? .auto }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "arcAppearance")
            NotificationCenter.default.post(name: .arcAppearanceChanged, object: nil)
        }
    }
}

// MARK: - Images

/// Symbol images, rendered once and shared.
@MainActor
enum ArcImages {
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        SymbolImages.symbol(name, size: size, weight: weight)
    }

    static func mask(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, scale: CGFloat) -> (CGImage, NSSize)? {
        SymbolImages.mask(name, size: size, weight: weight, scale: scale)
    }

    static func render(_ size: NSSize, scale: CGFloat, _ draw: () -> Void) -> CGImage? {
        SymbolImages.render(size, scale: scale, draw)
    }

    static func emoji(_ text: String, size: CGFloat) -> NSImage { SymbolImages.emoji(text, size: size) }
}

extension CATransaction {
    static func arcWithoutAnimation(_ body: () -> Void) {
        begin()
        setDisableActions(true)
        body()
        commit()
    }
}

extension URL {
    /// What Arc's address pill shows: the IDN-safe host without credentials or "www.".
    @MainActor var arcDisplayHost: String {
        if scheme == InternalPages.scheme { return absoluteString }
        if isFileURL { return lastPathComponent }
        let (text, hostLength) = URLDisplay.parts(self)
        if hostLength > 0 { return (text as NSString).substring(to: hostLength) }
        return text
    }

    /// Same page for Arc's "pinned tab moved away" check (ignores scheme, www,
    /// trailing slash, query and fragment).
    func arcSamePage(as other: URL?) -> Bool {
        guard let other else { return false }
        func key(_ url: URL) -> String {
            var host = url.host?.lowercased() ?? ""
            if host.hasPrefix("www.") { host.removeFirst(4) }
            var path = url.path
            while path.hasSuffix("/") { path.removeLast() }
            return host + path
        }
        return key(self) == key(other)
    }
}

extension Tab {
    /// The title Arc's sidebar shows: the page title without a trailing site
    /// name ("Kite - Wikipedia" on wikipedia.org → "Kite").
    @MainActor var arcSidebarTitle: String { Self.arcTrimSiteName(displayTitle, host: url?.host) }

    nonisolated static func arcTrimSiteName(_ title: String, host: String?) -> String {
        guard let host = host?.lowercased(), !host.isEmpty else { return title }
        let labels = host.split(separator: ".").map(String.init)
        // "en.wikipedia.org" → ["wikipedia", "en"]; "www.apple.com" → ["apple", "www"].
        let names = Set(labels.dropLast().filter { $0 != "www" && $0.count > 1 })
        guard !names.isEmpty else { return title }
        for separator in [" - ", " | ", " — ", " – ", " · ", " :: "] {
            guard let range = title.range(of: separator, options: .backwards) else { continue }
            let site = title[range.upperBound...].lowercased().filter { $0.isLetter || $0.isNumber }
            let head = title[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            guard !head.isEmpty, !site.isEmpty else { continue }
            if names.contains(where: { $0.filter { $0.isLetter || $0.isNumber } == site }) { return head }
        }
        return title
    }
}
