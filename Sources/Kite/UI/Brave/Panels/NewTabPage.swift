import AppKit
import ImageIO
import IOSurface
import UniformTypeIdentifiers

// Native New Tab Pages (no web view, so an empty tab costs no web process).
// Normal windows: the picture, optional clock, top sites and customize gear
// (searches and addresses go in the address bar, which has the focus). Private windows: Brave's private-window
// explanation page. One view per window is reused across its empty tabs.

@MainActor
enum NewTabPages {
    /// One page per window, dropped when the window closes. (An NSMapTable with
    /// weak keys keeps its values until it happens to resize, so closed windows'
    /// pages — wallpaper layers included — lingered.)
    private struct Entry {
        weak var controller: BrowserWindowController?
        let view: NSView
        let observer: NSObjectProtocol?
        /// Which preset's page it is: switching interface builds that preset's page.
        let kind: String
    }
    private static var pages: [ObjectIdentifier: Entry] = [:]

    /// The window's page of `kind` ("brave" by default; another chrome may
    /// pass its own kind and builder).
    static func view(for tab: Tab, controller: BrowserWindowController, kind: String = "brave",
                     make: (() -> NSView)? = nil) -> NSView {
        prune()
        let key = ObjectIdentifier(controller)
        if let entry = pages[key], entry.controller === controller {
            if entry.kind == kind { return entry.view }
            forget(key)
        }
        let view: NSView = make?() ?? (controller.model.isPrivate
            ? PrivateNewTabPage(controller: controller)
            : BraveNewTabPage(controller: controller))
        let observer = controller.window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { forget(key) }
            }
        }
        pages[key] = Entry(controller: controller, view: view, observer: observer, kind: kind)
        return view
    }

    /// Number of cached pages (tests).
    static var count: Int { prune(); return pages.count }

    private static func forget(_ key: ObjectIdentifier) {
        guard let entry = pages.removeValue(forKey: key) else { return }
        if let observer = entry.observer { NotificationCenter.default.removeObserver(observer) }
        entry.view.removeFromSuperview()
    }

    private static func prune() {
        for (key, entry) in pages where entry.controller == nil { forget(key) }
    }
}

/// NTP settings stored in UserDefaults (Brave's defaults: clock off).
enum NTPSettings {
    private static func flag(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) == nil ? value : UserDefaults.standard.bool(forKey: key)
    }
    static var showClock: Bool {
        get { flag("ntpShowClock", default: false) }
        set { UserDefaults.standard.set(newValue, forKey: "ntpShowClock") }
    }
    static var showTopSites: Bool {
        get { flag("ntpShowTopSites", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "ntpShowTopSites") }
    }
}

/// The new tab page's picture, decoded off the main thread and shared by every NTP as
/// layer contents. It is one IOSurface, which the window server shows as it is (Core Animation
/// makes a copy of its own from a CGImage, 2 × 21 MB for a picture on a Retina display), and while no NTP is on screen the surface is volatile: it doesn't count as
/// Kite's memory, and only macOS short of memory takes it (then it is decoded again). The user's own picture (Settings ▸ Appearance ▸ New tab
/// page ▸ Background image), else Kite's valley (Resources/Pages/valley.heic): the website's front-page
/// painting, rendered by its code at 5120 px (website/SOURCES.md), enough for a 5K display.
@MainActor
enum Wallpaper {
    /// Posted when the user picks another picture or goes back to Kite's.
    static let didChange = Notification.Name("KiteWallpaperDidChange")
    /// The user's picture's file name (shown in Settings); nil: Kite's landscape.
    static let nameKey = "ntpWallpaperName"
    /// Pictures larger than this aren't copied (a wallpaper needs a few MB at most).
    nonisolated static let maxFileSize = 100 * 1024 * 1024

    private(set) static var picture: Picture?
    struct Picture: @unchecked Sendable {   // handed over once, from the decoding queue to the main thread
        /// What a layer shows: the surface, or the image itself if none could be made.
        let contents: AnyObject
        let size: CGSize
        var surface: IOSurface? { contents as? IOSurface }
        /// Makes the surface's memory volatile or not (kIOSurfacePurgeable…); returns its state until now.
        @discardableResult func setPurgeable(_ state: Purgeable) -> Purgeable? {
            guard let surface else { return nil }
            var old: UInt32 = 0
            guard IOSurfaceSetPurgeable(unsafeBitCast(surface, to: IOSurfaceRef.self), state.rawValue, &old) == KERN_SUCCESS else { return nil }
            return Purgeable(rawValue: old)
        }
    }
    enum Purgeable: UInt32 { case nonVolatile, volatile, empty, keepCurrent }
    /// The valley's night sky: what shows until a picture is decoded.
    nonisolated static let nightSky = ArcRGB(0x22 / 255.0, 0x38 / 255.0, 0x6D / 255.0)
    /// The picture's mean color along its top, for the bars over it (`BraveChrome.glassColors`).
    private(set) static var topColor = nightSky
    private static var loading = false
    private static var generation = 0
    private static var waiters: [() -> Void] = []

    /// The copy of the user's picture (so moving or deleting the original keeps it).
    static var customFile: URL { AppPaths.support.appendingPathComponent("NTP Wallpaper", isDirectory: false) }
    static var customName: String? { UserDefaults.standard.string(forKey: nameKey) }

    /// NTPs on screen (`BraveNewTabPage.viewDidMoveToWindow`).
    private static var shown = 0

    static func pageAppeared() {
        shown += 1
        guard shown == 1, let picture, picture.surface != nil else { return }
        let old = picture.setPurgeable(.nonVolatile)
        if old == nil || old == .empty { Self.picture = nil }   // macOS took it: `load` decodes it again
    }

    static func pageLeft() {
        shown -= 1
        // After the page's window has drawn without it.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if shown == 0 { picture?.setPurgeable(.volatile) }
            }
        }
    }

    #if DEBUG
    static var stateForTesting: Purgeable? { picture?.setPurgeable(.keepCurrent) }
    static var shownForTesting: Int { shown }
    static func emptyForTesting() { picture?.setPurgeable(.empty) }
    #endif

    static func load(_ completion: @escaping () -> Void) {
        if picture != nil { completion(); return }
        waiters.append(completion)
        guard !loading else { return }
        loading = true
        let started = generation
        let custom = customName != nil ? customFile : nil
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Pages/valley.heic")
        let maxPixels = maxPixelSize()
        DispatchQueue.global(qos: .userInitiated).async {
            var decoded = custom.flatMap { decode($0, maxPixels: maxPixels) }
            if decoded == nil, let bundled { decoded = decode(bundled, maxPixels: maxPixels) }
            let result = decoded.map(makePicture), top = decoded.flatMap(topColor) ?? nightSky
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // A newer pick or reset started its own load: this result is stale.
                    guard started == generation else { return }
                    picture = result
                    if shown == 0 { picture?.setPurgeable(.volatile) }
                    topColor = top
                    loading = false
                    let callbacks = waiters
                    waiters = []
                    callbacks.forEach { $0() }
                }
            }
        }
    }

    /// Big enough for the largest screen (aspect fill), never the full size of a
    /// 50-megapixel photo: a thumbnail decode, EXIF orientation applied.
    private static func maxPixelSize() -> Int {
        let side = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 2880
        return Int(min(max(side, 1440), 5120))
    }

    nonisolated static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// Of the top eighth, about what a window's shape may crop and what its edge then shows.
    nonisolated private static func topColor(of image: CGImage) -> ArcRGB? {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let top = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: max(1, image.height / 8))),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(top, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return ArcRGB(CGFloat(pixel[0]) / 255, CGFloat(pixel[1]) / 255, CGFloat(pixel[2]) / 255)
    }

    nonisolated private static func makePicture(_ image: CGImage) -> Picture {
        let size = CGSize(width: image.width, height: image.height)
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let surface = IOSurface(properties: [.width: image.width, .height: image.height, .bytesPerElement: 4,
                                                   .pixelFormat: 0x42475241 /* BGRA */]) else { return Picture(contents: image, size: size) }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(data: surface.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: surface.bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return Picture(contents: image, size: size) }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        if let profile = space.copyPropertyList() { IOSurfaceSetValue(unsafeBitCast(surface, to: IOSurfaceRef.self), kIOSurfaceColorSpace, profile) }
        return Picture(contents: surface, size: size)
    }

    /// Drops the decoded picture and tells every NTP to load the current one.
    private static func changed() {
        generation += 1
        picture = nil
        loading = false
        NotificationCenter.default.post(name: didChange, object: nil)
        if !waiters.isEmpty { load {} }
    }

    /// Settings ▸ Choose…: an open panel for any picture; it's checked (decoded) and
    /// copied into Kite's folder. Replies the picture's name, nil when cancelled.
    static func choose(for window: NSWindow?, reply: @escaping @MainActor (String?, String?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a picture for the new tab page"
        panel.prompt = "Choose"
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { reply(nil, nil); return }
            install(url, reply: reply)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    /// Copies `url` as the user's picture once it decodes (off the main thread).
    static func install(_ url: URL, reply: @escaping @MainActor (String?, String?) -> Void) {
        let destination = customFile
        DispatchQueue.global(qos: .userInitiated).async {
            let error: String? = {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= maxFileSize else { return "This picture is too large (over 100 MB)." }
                guard decode(url, maxPixels: 64) != nil else { return "Kite can’t open this picture." }
                let fm = FileManager.default
                let temp = destination.deletingLastPathComponent()
                    .appendingPathComponent(".NTP Wallpaper-\(UUID().uuidString)", isDirectory: false)
                do {
                    try fm.copyItem(at: url, to: temp)
                    if fm.fileExists(atPath: destination.path) {
                        _ = try fm.replaceItemAt(destination, withItemAt: temp)
                    } else {
                        try fm.moveItem(at: temp, to: destination)
                    }
                    return nil
                } catch {
                    try? fm.removeItem(at: temp)
                    return "Kite couldn’t copy this picture: \(error.localizedDescription)"
                }
            }()
            let name = url.lastPathComponent
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let error { reply(nil, error); return }
                    UserDefaults.standard.set(name, forKey: nameKey)
                    changed()
                    reply(name, nil)
                }
            }
        }
    }

    /// Settings ▸ Use Kite’s: back to the valley; the copy is deleted.
    static func reset() {
        UserDefaults.standard.removeObject(forKey: nameKey)
        try? FileManager.default.removeItem(at: customFile)
        changed()
    }
}

// MARK: - Brave NTP

@MainActor
final class BraveNewTabPage: NSView {
    private weak var controller: BrowserWindowController?
    private let background = CALayer()
    private let clock = PassiveLabel(labelWithString: "")
    private var clockTimer: Timer?
    private var clockIsNarrow: Bool?
    private let gear = IconButton(icon: .settings, size: 34, iconSize: 18, label: "Customize")
    private var tileScroll: NSScrollView?
    private let topSites = NSView()
    private var tiles: [TopSiteTile] = []
    private static var cachedSites: [HistoryStore.Entry] = []

    init(controller: BrowserWindowController) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        wantsLayer = true
        layer?.backgroundColor = Wallpaper.nightSky.color.cgColor
        layer?.masksToBounds = true
        background.contentsGravity = .resizeAspectFill
        background.masksToBounds = true
        background.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(background)

        addSubview(clock)
        gear.tint = NSColor.white.withAlphaComponent(0.9)
        gear.onClick = { [weak self] in self?.showCustomizeMenu() }
        addSubview(gear)

        NotificationCenter.default.addObserver(self, selector: #selector(wallpaperDidChange), name: Wallpaper.didChange, object: nil)
    }

    /// Another picture was chosen in Settings: shown now if this page is on screen, else when it next is.
    @objc private func wallpaperDidChange() {
        background.contents = nil
        wallpaper = nil
        if window != nil { showWallpaper() }
    }

    private var wallpaper: Wallpaper.Picture?
    /// Counted in `Wallpaper.pageAppeared`.
    private var countsAsShown = false
    #if DEBUG
    var pictureForTesting: AnyObject? { background.contents as AnyObject? }
    #endif

    private func showWallpaper() {
        Wallpaper.load { [weak self] in
            guard let self, let picture = Wallpaper.picture, self.wallpaper?.contents !== picture.contents else { return }
            self.background.contents = picture.contents
            self.wallpaper = picture
            (self.controller?.chrome as? BraveChrome)?.applyPalette()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = 0.2
            self.background.add(fade, forKey: "fade")
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if countsAsShown != (window != nil) {
            countsAsShown = window != nil
            if countsAsShown { Wallpaper.pageAppeared() } else { Wallpaper.pageLeft() }
        }
        guard window != nil else {
            clockTimer?.invalidate()
            clockTimer = nil
            return
        }
        showWallpaper()
        refresh()
        ImportPrompt.attach(to: self, isPrivate: controller?.model.isPrivate ?? false)   // one dismissible import card
    }

    /// Re-reads settings and top sites (each time the page is shown).
    func refresh() {
        clock.isHidden = !NTPSettings.showClock
        tileScroll?.isHidden = !NTPSettings.showTopSites
        if clock.isHidden {
            clockTimer?.invalidate()
            clockTimer = nil
        } else {
            updateClock()
        }
        if NTPSettings.showTopSites {
            buildTiles(Self.cachedSites)
            HistoryStore.shared.topSites(limit: 7) { entries in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        Self.cachedSites = entries
                        self?.buildTiles(entries)
                    }
                }
            }
        }
        needsLayout = true
    }

    // MARK: Clock

    /// Built off the main thread on first use (a localized template costs ~8 ms).
    private static var timeFormatter: DateFormatter?
    private static var formatterLoading = false

    // The standard top-site layout switches the clock at Brave's 1075 pt breakpoint.
    private var usesSmallClock: Bool {
        bounds.width < 1075
    }

    private func updateClock() {
        guard window != nil, !clock.isHidden else { return }
        guard let formatter = Self.timeFormatter else {
            guard !Self.formatterLoading else { return }
            Self.formatterLoading = true
            DispatchQueue.global(qos: .userInitiated).async {
                let formatter = DateFormatter()
                formatter.setLocalizedDateFormatFromTemplate("jmm")
                _ = formatter.string(from: Date())
                let box = UncheckedBox(formatter)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        Self.timeFormatter = box.value
                        if self?.clock.isHidden == false { self?.updateClock(); self?.needsLayout = true }
                    }
                }
            }
            return
        }
        let text = formatter.string(from: Date())
        // Split "10:07 PM" into the time and a small day period, like Brave.
        var time = text, period = ""
        if let range = text.range(of: #"\s?[^\d:\s]+$"#, options: .regularExpression) {
            time = String(text[..<range.lowerBound])
            period = text[range].trimmingCharacters(in: .whitespaces)
        }
        let narrow = usesSmallClock
        clockIsNarrow = narrow
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.33)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        let white = NSColor.white.withAlphaComponent(0.9)
        let string = NSMutableAttributedString(string: time, attributes: [
            .font: NSFont.systemFont(ofSize: narrow ? 16 : 56, weight: .medium), .foregroundColor: white, .shadow: shadow])
        if !period.isEmpty && !narrow {
            string.append(NSAttributedString(string: " " + period, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: white, .shadow: shadow,
                .baselineOffset: 28]))
        }
        clock.attributedStringValue = string
        clock.frame.size = clock.fittingSize
        clockTimer?.invalidate()
        let next = ceil(Date().timeIntervalSince1970 / 60) * 60 + 0.05
        clockTimer = Timer.scheduledTimer(withTimeInterval: next - Date().timeIntervalSince1970, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateClock() }
        }
    }

    // MARK: Top sites

    private func buildTiles(_ entries: [HistoryStore.Entry]) {
        guard window != nil, NTPSettings.showTopSites else { return }
        if entries.elementsEqual(tiles, by: { $0.url == $1.entry.url && $0.title == $1.entry.title }) {
            tiles.forEach { $0.refreshIcon() }
            return
        }
        if tileScroll == nil, !entries.isEmpty {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.horizontalScrollElasticity = .none
            scroll.verticalScrollElasticity = .none
            scroll.documentView = topSites
            addSubview(scroll, positioned: .below, relativeTo: gear)
            tileScroll = scroll
        }
        tiles.forEach { $0.removeFromSuperview() }
        tiles = entries.prefix(7).map { entry in
            let tile = TopSiteTile(entry: entry)
            tile.onOpen = { [weak self] url in self?.controller?.open(url) }
            topSites.addSubview(tile)
            return tile
        }
        needsLayout = true
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.frame = convertToLayer(bounds)
        CATransaction.commit()
        let w = bounds.width

        if !clock.isHidden {
            let narrow = usesSmallClock
            if narrow != clockIsNarrow { updateClock() }
            clock.frame.origin = NSPoint(x: narrow ? 20 : 32, y: narrow ? 20 : 32)
        }
        gear.frame = NSRect(x: w - (w < 1075 ? 12 : 24) - 34, y: w < 1075 ? 12 : 24, width: 34, height: 34)

        if let tileScroll, !tileScroll.isHidden, !tiles.isEmpty {
            let rowW = CGFloat(tiles.count) * 72
            // Brave reserves 112 pt around the grid and shows whole 72 pt tiles.
            let columns = max(4, floor((w - 112) / 72))
            let visibleWidth = min(rowW, columns * 72, max(0, w - 32))
            tileScroll.frame = NSRect(x: ((w - visibleWidth) / 2).rounded(), y: 32, width: visibleWidth, height: 82)
            topSites.frame = NSRect(x: 0, y: 0, width: rowW, height: 82)
            for (index, tile) in tiles.enumerated() {
                tile.frame = NSRect(x: CGFloat(index) * 72, y: 0, width: 72, height: 82)
            }
        }
    }

    // MARK: Customize

    private func showCustomizeMenu() {
        let menu = NSMenu(title: "Customize")
        menu.autoenablesItems = false
        let header = NSMenuItem.kiteSectionHeader(title: "Customize Dashboard")
        menu.addItem(header)
        func toggle(_ title: String, _ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) {
            let item = ClosureMenuItem(title) { [weak self] in set(!get()); self?.refresh() }
            item.state = get() ? .on : .off
            menu.addItem(item)
        }
        toggle("Show clock", { NTPSettings.showClock }, { NTPSettings.showClock = $0 })
        toggle("Show top sites", { NTPSettings.showTopSites }, { NTPSettings.showTopSites = $0 })
        menu.popUp(positioning: nil, at: NSPoint(x: gear.frame.maxX - 220, y: gear.frame.maxY + 4), in: self)
    }
}

/// 72 × 82 tile: 56 pt rounded glass square with a 32 pt favicon, title below.
@MainActor
final class TopSiteTile: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var onOpen: ((URL) -> Void)?
    fileprivate let entry: HistoryStore.Entry
    private let box = SurfaceView(fill: NSColor(srgbRed: 217 / 255, green: 217 / 255, blue: 222 / 255, alpha: 0.56), radius: 16)
    private let icon = PassiveImageView()
    private let title = PassiveLabel(labelWithString: "")
    private var area: NSTrackingArea?

    init(entry: HistoryStore.Entry) {
        self.entry = entry
        super.init(frame: NSRect(x: 0, y: 0, width: 72, height: 82))
        box.frame = NSRect(x: 8, y: 0, width: 56, height: 56)
        addSubview(box)
        icon.frame = NSRect(x: 12, y: 12, width: 32, height: 32)
        icon.imageScaling = .scaleProportionallyUpOrDown
        refreshIcon()
        box.addSubview(icon)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 4
        let name = entry.title.isEmpty ? displayHost(entry.url) : entry.title
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        title.attributedStringValue = NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white,
            .shadow: shadow, .paragraphStyle: style])
        title.frame = NSRect(x: 0, y: 64, width: 72, height: 18)
        addSubview(title)
        toolTip = entry.url.absoluteString
        setAccessibilityRole(.link)
        setAccessibilityLabel(name)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    fileprivate func refreshIcon() {
        if let favicon = FaviconStore.shared.cachedIcon(for: entry.url) {
            if icon.image !== favicon { icon.contentTintColor = nil; icon.image = favicon }
        } else if icon.image == nil {
            icon.image = BraveIcons.image(.globe, size: 24)
            icon.contentTintColor = NSColor(kiteHex: 0x5E5E62, alpha: 0.6)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area!)
    }

    override func mouseEntered(with event: NSEvent) {
        box.fill = NSColor(srgbRed: 217 / 255, green: 217 / 255, blue: 222 / 255, alpha: 0.66)
    }
    override func mouseExited(with event: NSEvent) {
        box.fill = NSColor(srgbRed: 217 / 255, green: 217 / 255, blue: 222 / 255, alpha: 0.56)
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onOpen?(entry.url) }
    }
    override func accessibilityPerformPress() -> Bool { onOpen?(entry.url); return true }
}

// MARK: - Private window NTP

/// Brave's private-window page: dark plum background with fine wave lines,
/// "Private Window" pill, logo, "Search the web privately" box, explanation card.
@MainActor
final class PrivateNewTabPage: NSView, NSTextFieldDelegate {
    private weak var controller: BrowserWindowController?
    private let waves = CAShapeLayer()
    private var wavesSize = NSSize.zero
    private let pill = SurfaceView(fill: NSColor(kiteHex: 0x403948), radius: 6)
    private let logo = PassiveImageView()
    private let wordmark = PassiveLabel(labelWithString: "")
    private let searchBox = SurfaceView(fill: NSColor(kiteHex: 0x4F4957), radius: 8)
    private let searchField = NSTextField()
    private let searchIcon = makeIcon(.search, size: 19, tint: NSColor(kiteHex: 0xF0516D))
    private let card = SurfaceView(fill: NSColor(kiteHex: 0x1A1226), radius: 8)
    private let cardBody = PassiveLabel(wrappingLabelWithString: "")
    private static var cardDismissed = false

    init(controller: BrowserWindowController) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(kiteHex: 0x1E1628).cgColor
        waves.fillColor = nil
        waves.strokeColor = NSColor(white: 1, alpha: 0.07).cgColor
        waves.lineWidth = 1
        waves.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(waves)

        addSubview(pill)
        let glasses = makeIcon(.privateWindowMenu, size: 16, tint: .white)
        pill.place(glasses, x: 14, midY: 16, size: NSSize(width: 24, height: 20))
        pill.place(makeLabel("Private Window", size: 15, weight: .semibold, color: .white), x: 46, midY: 16)
        pill.frame = NSRect(x: 24, y: 24, width: 46 + pill.subviews[1].frame.width + 16, height: 32)

        // The system app icon: follows light/dark (Assets.car), already loaded by AppKit, drawn lazily.
        logo.image = NSApp.applicationIconImage
        logo.imageScaling = .scaleProportionallyUpOrDown
        addSubview(logo)
        wordmark.stringValue = AppInfo.name.lowercased()
        wordmark.font = .systemFont(ofSize: 60, weight: .bold)
        wordmark.textColor = .white
        addSubview(wordmark)

        addSubview(searchBox)
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 15)
        searchField.textColor = .white
        searchField.placeholderAttributedString = NSAttributedString(string: "Search the web privately", attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(kiteHex: 0xC4BFCA)])
        searchField.delegate = self
        searchField.contentType = .addressField
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchBox.addSubview(searchField)
        searchBox.addSubview(searchIcon)

        addSubview(card)
        card.place(makeLabel("Private Window", size: 15, weight: .bold, color: .white), x: 24, midY: 32)
        let close = IconButton(icon: .close, size: 28, iconSize: 18, label: "Close")
        close.tint = NSColor(white: 1, alpha: 0.85)
        close.onClick = { [weak self] in
            Self.cardDismissed = true
            self?.card.isHidden = true
        }
        card.place(close, x: 284 - 50, midY: 32, size: NSSize(width: 28, height: 28))
        cardBody.stringValue = "\(AppInfo.name) never remembers what you do in a Private Window. Sites you visit won't show up in your history. Cookies, form data, and site data vanish once you close all open private windows. Note that your activity could still be visible to your internet service provider, passive network observers, or your employer (if you're using a work machine or network)."
        cardBody.font = .systemFont(ofSize: 13)
        cardBody.textColor = NSColor(white: 1, alpha: 0.92)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 18
        style.maximumLineHeight = 18
        cardBody.attributedStringValue = NSAttributedString(string: cardBody.stringValue, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 1, alpha: 0.92), .paragraphStyle: style])
        card.addSubview(cardBody)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        card.isHidden = Self.cardDismissed
        if window == nil { searchField.stringValue = "" }
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        if bounds.size != wavesSize {
            wavesSize = bounds.size
            waves.frame = bounds
            waves.path = Self.wavePath(size: bounds.size)
        }
        let centerY = (h * 0.343).rounded()
        let wordSize = wordmark.fittingSize
        let groupW = 64 + 8 + wordSize.width
        let x0 = ((w - groupW) / 2).rounded()
        logo.frame = NSRect(x: x0, y: centerY - 34, width: 68, height: 68)
        wordmark.frame = NSRect(x: x0 + 72, y: centerY - wordSize.height / 2, width: wordSize.width, height: wordSize.height)
        let searchW = min(592, w - 48)
        searchBox.frame = NSRect(x: ((w - searchW) / 2).rounded(), y: centerY + 74, width: searchW, height: 52)
        searchField.frame = NSRect(x: 16, y: 16, width: searchW - 64, height: 20)
        searchIcon.frame = NSRect(x: searchW - 40, y: 14, width: 24, height: 24)

        let bodyW: CGFloat = 284 - 48
        let bodyH = cardBody.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: bodyW, height: 1000)).height
        let cardH = 56 + bodyH + 20
        card.frame = NSRect(x: 24, y: h - 30 - cardH, width: 284, height: cardH)
        cardBody.frame = NSRect(x: 24, y: 56, width: bodyW, height: bodyH)
        card.isHidden = Self.cardDismissed || card.frame.minY < searchBox.frame.maxY + 16
    }

    /// Fine flowing lines like Brave's private background (one shape layer).
    private static func wavePath(size: NSSize) -> CGPath {
        let path = CGMutablePath()
        let lines = 46
        for i in 0..<lines {
            let t = CGFloat(i) / CGFloat(lines - 1)
            let base = -size.height * 0.15 + t * size.height * 1.3
            let amplitude = size.height * (0.10 + 0.08 * t)
            let phase = t * 1.4
            var first = true
            var x: CGFloat = 0
            while x <= size.width + 20 {
                let u = x / max(size.width, 1)
                let y = base - amplitude * sin(u * .pi * 1.2 + phase) + size.height * 0.12 * u * u
                if first { path.move(to: CGPoint(x: x, y: y)); first = false } else { path.addLine(to: CGPoint(x: x, y: y)) }
                x += 16
            }
        }
        return path
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        searchField.stringValue = ""
        controller?.navigate(text)
        return true
    }
}
