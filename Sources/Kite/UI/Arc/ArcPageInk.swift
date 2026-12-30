import AppKit
import WebKit

/// The colorful sidebar's ink (Settings ▸ Appearance): light, dark or both at once, after the
/// edge of the page in front.
///
/// The surface itself needs none of this: it is the page, drawn by the render server
/// (ArcSidebarGlass.swift), and its color map keeps either ink readable on any page. So what
/// happens here can be a frame late, or wrong for a moment, without the sidebar ever showing a
/// stale color, a band, or a label that cannot be read.
///
/// A reading belongs to the document that is on screen. A navigation keeps the old page (and
/// its ink) until the new one has drawn; a tab switch takes the tab's own last reading in the
/// same transaction; a page never read yet starts from the background color WebKit reports.
///
/// The Horizontal layout's tab strip and toolbar (`BraveChrome`) take the page's top edge the same way.
@MainActor
protocol PageInkHost: AnyObject {
    var model: BrowserModel { get }
    var pageInk: ArcPageInk! { get }
    /// The side of the page the colored chrome lies along.
    var inkEdge: PageEdge { get }
    /// The chrome's root view.
    var inkView: NSView { get }
    /// How far the mirrored page reaches out of its edge.
    var mirrorDepth: CGFloat { get }
    /// The tab whose page the chrome takes its colors from: the selected one, or (Vertical) in a
    /// split the pane along the sidebar (`SplitGroup.pane(along:)`), whichever pane has the focus.
    var inkTab: Tab? { get }
    func refreshColors()
    func applyPalette()
}

/// `trailing`: the right edge (the Vertical sidebar on the right).
enum PageEdge { case leading, trailing, top }

@MainActor
final class ArcPageInk {
    private unowned let chrome: any PageInkHost
    private var model: BrowserModel { chrome.model }

    /// The page's edge as last read, top to bottom or left to right (`ArcGlassRead.rowCount` colors).
    private(set) var rows: [ArcRGB] = []
    /// The map and the ink in use.
    private(set) var read = ArcGlassRead.uniform(dark: false)

    private struct Reading {
        var rows: [ArcRGB]
        var read: ArcGlassRead
    }
    private var readings: [UUID: Reading] = [:]
    private weak var page: WKWebView?
    private var tabID: UUID?
    /// The page in front committed a new document that has not drawn yet: the old one is still
    /// on screen. What is read meanwhile waits here.
    private var waitsForPaint = false
    private var held: [ArcRGB]?
    /// The styles said one thing and the pixels another (a background drawn by a pseudo-element,
    /// say): this document is read from pixels only.
    private weak var mistrusted: WKWebView?
    private var snapshotting = false
    private var snapshotAgain = false
    private var generation = 0
    private var settle: DispatchWorkItem?
    /// Readings taken from a snapshot, and snapshots that only checked a reading (tests).
    private(set) var sampleCount = 0, checkCount = 0
    /// The slowest snapshot, request to answer (tests).
    var slowest: CFTimeInterval = 0
    /// The page in front moved or changed, and the chrome is taking its new colors.
    private(set) var isFollowing = false
    private var checking = false, checkAgain = false, doubted = false
    private var nextCheck: CFTimeInterval = 0

    init(chrome: any PageInkHost) { self.chrome = chrome }

    /// The setting is on and this is not a private window.
    /// Vertical: Sidebar color ▸ Page colors; Horizontal: Colorful tabs and toolbar.
    var isOn: Bool {
        let wanted = chrome.inkEdge == .top ? Preferences.shared.arcColorfulSidebar : Preferences.shared.arcSidebarColor == .page
        return wanted && !model.isPrivate && model.selectedTab?.isPrivate != true
    }

    /// The tab in front shows a page whose colors the sidebar takes.
    var isActive: Bool {
        guard isOn, let tab = chrome.inkTab, tab.webView != nil else { return false }
        return ArcPageTone.counts(tab.url)
    }

    /// `rows` as the glass shows them, before its color map.
    var blurredRows: [ArcRGB] {
        let size = chrome.inkView.bounds.size
        let share = chrome.inkEdge == .top ? ArcSidebarGround.topBlur / max(1, size.width) : ArcSidebarGround.blur / max(1, size.height)
        return ArcGlassRead.blurred(rows, sigma: share * CGFloat(rows.count))
    }

    private var forcesDark: Bool {
        let scheme = chrome.inkTab?.url?.scheme?.lowercased()
        return WebsiteDarkMode.enabled && (scheme == "https" || scheme == "http")
    }

    // MARK: Events

    /// Another tab, another page in the tab, the setting, the color mode: start over from what is known now.
    func update() {
        guard isActive, let tab = chrome.inkTab, let page = tab.webView else { leave(); return }
        if page !== self.page || tab.id != tabID {
            let sameTab = tab.id == tabID
            leave()
            self.page = page
            tabID = tab.id
            // A tab that was asleep (or never loaded) has drawn nothing: its web view is still the window's blank, and
            // the script would read the empty document behind it, which is white in every color mode.
            waitsForPaint = tab.layoutAt == nil && tab.loadEndedAt == nil
            // In the same tab the old page stays on screen until the new one has drawn, and so does its ink.
            if let known = readings[tab.id], !waitsForPaint || sameTab {
                rows = known.rows
                read = known.read
            } else {
                take(Array(repeating: backdrop(of: page, in: tab), count: ArcGlassRead.rowCount), keeps: false)
            }
        }
        // Again with the settings and the window size of now.
        take(rows, keeps: readings[tab.id] != nil)
        follow()
    }

    /// Reads the page in front again (a layout, a presentation, the end of fullscreen).
    func follow(freshDocument: Bool = false) {
        guard isActive, let page, page === chrome.inkTab?.webView, canRead(page) else { return }
        ArcPageEdge.shared.follow(page, chrome.inkEdge, for: self, freshDocument: freshDocument)
    }

    func committed(_ tab: Tab) {
        readings[tab.id] = nil
        guard tab.id == tabID, tab.webView === page else { return }
        startOver()
        waitsForPaint = tab.layoutAt == nil
        follow(freshDocument: true)
    }

    /// The document that committed is on screen now.
    func painted(_ tab: Tab) {
        guard tab.id == tabID, tab.webView === page else { return }
        waitsForPaint = false
        if let held { self.held = nil; show(held, follows: false) }
        follow()
    }

    func tabChanged(_ tab: Tab, _ field: Tab.Field) {
        guard tab === chrome.inkTab else {
            // A page that moved on in the background is read afresh when it comes to the front.
            if field == .loading { readings[tab.id] = nil }
            return
        }
        switch field {
        case .loading:
            // A load that ended without a visible layout (an empty page) shows what it has.
            if !tab.isLoading, waitsForPaint { painted(tab) } else if !tab.isLoading { follow() }
        case .url:
            chrome.refreshColors()
            // pushState: the page may redraw now or a little later.
            let generation = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated { if let self, generation == self.generation { self.follow() } }
            }
        default: break
        }
    }

    /// Light ⇄ dark mode: pages may take other colors. WebKit restyles them in its next frames.
    func appearanceChanged() {
        readings.removeAll()
        startOver()
        follow()
        let generation = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated { if let self, generation == self.generation { self.follow() } }
        }
    }

    func leave() {
        startOver()
        if let page { ArcPageEdge.shared.stop(page, for: self) }
        page = nil
        tabID = nil
    }

    /// Forgets closed tabs.
    func prune() {
        guard !readings.isEmpty else { return }
        let live = Set(model.allTabs.map(\.id))
        readings = readings.filter { live.contains($0.key) }
    }

    /// What is under way belongs to another document.
    private func startOver() {
        generation += 1
        snapshotting = false
        snapshotAgain = false
        settle?.cancel()
        settle = nil
        rest?.cancel()
        rest = nil
        drift = 0
        recent = []
        checking = false
        checkAgain = false
        doubted = false
        mistrusted = nil
        waitsForPaint = false
        held = nil
    }

    // MARK: Readings

    /// The script's reading: nil where the edge is a picture, a gradient or a video.
    func edgeRead(_ rows: [ArcRGB]?, in page: WKWebView) {
        guard page === self.page, isActive else { return }
        guard var rows, mistrusted !== page else {
            if !waitsForPaint { snapshot() }
            return
        }
        // The engine darkens the page while it paints: the styles still tell the site's own light colors.
        if forcesDark { rows = rows.map(\.forcedDark) }
        snapshotAgain = false
        if waitsForPaint { held = rows } else {
            show(rows)
            check()
            checkOnceSettled()
        }
    }

    /// `follows`: the same page moved or changed. A new page brings its ink at once.
    private func show(_ rows: [ArcRGB], follows: Bool = true) {
        let before = (self.rows, read)
        if follows { measure(rows) } else { drift = 0; recent = [] }
        take(rows, keeps: true)
        guard read != before.1 || !zip(self.rows, before.0).allSatisfy({ $0.near($1) }) else { return }
        isFollowing = follows
        chrome.applyPalette()
        isFollowing = false
    }

    // MARK: Scrolling

    /// How long after a reading its ink is on screen: the way here and half a row's fade.
    private static let lead: CFTimeInterval = 0.07
    /// The readings of the last moment, and how fast the page's edge moves up, in rows a second.
    private var recent: [(at: CFTimeInterval, levels: [CGFloat])] = []
    private(set) var drift: CGFloat = 0
    private var rest: DispatchWorkItem?

    /// The ink is chosen for where a scrolling page will be when it shows, not where it was read. Once
    /// the page rests, it is chosen again for what is there.
    private func measure(_ rows: [ArcRGB]) {
        let now = CACurrentMediaTime(), levels = rows.map(\.level)
        recent.removeAll { now - $0.at > 0.12 }
        // Three readings that agree: a single jump (a key, a link to an anchor) says nothing about what follows.
        if recent.count >= 2, let old = recent.first, let last = recent.last, now - old.at > 0.024 {
            let whole = Self.shift(from: old.levels, to: levels), first = Self.shift(from: old.levels, to: last.levels)
            drift = whole.signum() == first.signum() && abs(whole) > abs(first) ? CGFloat(whole) / CGFloat(now - old.at) : 0
        } else if recent.count < 2 { drift = 0 }
        recent.append((now, levels))
        rest?.cancel()
        guard drift != 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.drift != 0, self.isActive, !self.rows.isEmpty else { return }
                self.drift = 0
                self.recent = []
                self.take(self.rows, keeps: true)
                self.isFollowing = true
                self.chrome.applyPalette()
                self.isFollowing = false
            }
        }
        rest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// By how many rows `new` is `old` moved up (negative: down); 0 when nothing says so clearly.
    static func shift(from old: [CGFloat], to new: [CGFloat]) -> Int {
        guard old.count == new.count, old.count > 8 else { return 0 }
        func error(_ shift: Int) -> CGFloat {
            let range = max(0, -shift)..<min(new.count, new.count - shift)
            return range.reduce(0) { $0 + abs(old[$1 + shift] - new[$1]) } / CGFloat(range.count)
        }
        let still = error(0)
        guard still > 0.004 else { return 0 }
        var best = (shift: 0, error: still * 0.6)   // a page that merely changed color did not move
        for step in 1...(old.count / 3) {
            for shift in [step, -step] { let e = error(shift); if e < best.error - 0.0001 { best = (shift, e) } }
        }
        return best.shift
    }

    static func moved(_ rows: [ArcRGB], by shift: CGFloat) -> [ArcRGB] {
        let shift = Int(max(-12, min(12, shift)).rounded())
        return shift == 0 ? rows : rows.indices.map { rows[max(0, min(rows.count - 1, $0 + shift))] }
    }

    private func take(_ rows: [ArcRGB], keeps: Bool) {
        // Only this page's own ink counts as the one to stay with.
        let previous = tabID.flatMap { readings[$0]?.read }
        self.rows = rows
        read = forcesDark ? .uniform(dark: true)
            : .make(Self.moved(blurredRows, by: drift * Self.lead), previous: previous, splits: chrome.inkEdge != .top)
        if keeps, let tabID { readings[tabID] = Reading(rows: rows, read: read) }
    }

    /// What a page not read yet most likely looks like.
    private func backdrop(of page: WKWebView, in tab: Tab) -> ArcRGB {
        // While nothing of the page is on screen, the window shows its own page color.
        let blank = chrome.inkView.effectiveAppearance.arcIsDark ? ArcRGB(gray: 0x1E / 255.0) : ArcRGB(gray: 1)
        guard tab.hasBeenPresented else { return blank }
        let key = "_pageExtendedBackgroundColor"
        guard page.responds(to: NSSelectorFromString(key)), let color = page.value(forKey: key) as? NSColor,
              color.alphaComponent > 0.9 else { return blank }
        return ArcRGB(color).map { forcesDark ? $0.forcedDark : $0 } ?? blank
    }

    private func canRead(_ page: WKWebView) -> Bool {
        !PageFullscreen.shared.isActive && page.fullscreenState == .notInFullscreen
    }

    // MARK: Pixels

    /// The styles' answer is compared with the pixels while the page moves, a few times a second: a picture
    /// that takes no clicks (`pointer-events: none`), a background image or a pseudo-element is on screen
    /// without the script seeing it, and may only scroll into view later. Once they disagree, the document
    /// is read from its pixels.
    private func check() {
        guard mistrusted == nil, let page, canRead(page) else { return }
        guard !checking else { checkAgain = true; return }
        checking = true
        let generation = generation, wait = max(0, nextCheck - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.generation, let page = self.page, self.canRead(page) else { return }
                let asked = self.rows, start = CACurrentMediaTime()
                self.checkCount += 1
                self.pixels(of: page) { [weak self, weak page] seen in
                    guard let self, generation == self.generation, let page, page === self.page else { return }
                    self.checking = false
                    // About a tenth of the time, but one slow snapshot does not put the next off for long.
                    let now = CACurrentMediaTime()
                    self.nextCheck = now + min(0.5, max(0.15, 10 * (now - start)))
                    let wrong = seen.map { Self.misread(before: asked, after: self.rows, $0) >= 5 } ?? false
                    if wrong, !self.doubted {
                        // Looked at again at once: a busy app can get the two readings far apart.
                        self.doubted = true
                        self.nextCheck = 0
                        self.check()
                        return
                    }
                    self.doubted = false
                    if wrong, let seen {
                        self.mistrusted = page
                        ArcPageEdge.shared.distrust(page)
                        self.show(seen)
                        self.snapshot()
                    } else if self.checkAgain {
                        self.checkAgain = false
                        self.check()
                    }
                }
            }
        }
    }

    /// How many rows show something the styles have nowhere near them, neither when the snapshot was asked for
    /// (`before`) nor when it came (`after`): the page may have scrolled on in between.
    static func misread(before: [ArcRGB], after: [ArcRGB], _ pixels: [ArcRGB]) -> Int {
        guard before.count == pixels.count, after.count == pixels.count else { return 0 }
        let styles = [before.map(\.level), after.map(\.level)], reach = pixels.count / 6
        return pixels.indices.reduce(0) { sum, i in
            let level = pixels[i].level, near = max(0, i - reach)...min(pixels.count - 1, i + reach)
            return sum + (styles.contains { row in near.contains { abs(row[$0] - level) <= 0.25 } } ? 0 : 1)
        }
    }

    /// Once more when the page has come to rest: a late image or web font.
    private func checkOnceSettled() {
        guard settle == nil else { return }
        let generation = generation
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if let self, generation == self.generation { self.check() } }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// One snapshot at a time; a change meanwhile asks for one more when it is back.
    private func snapshot() {
        guard !snapshotting else { snapshotAgain = true; return }
        guard let page, canRead(page) else { return }
        snapshotting = true
        sampleCount += 1
        let generation = generation
        pixels(of: page) { [weak self, weak page] seen in
            guard let self, generation == self.generation, let page, page === self.page else { return }
            self.snapshotting = false
            if let seen { self.show(seen) }
            if self.snapshotAgain { self.snapshotAgain = false; self.snapshot() }
        }
    }

    /// The columns the mirror spreads under the sidebar.
    private func pixels(of page: WKWebView, _ done: @escaping @MainActor ([ArcRGB]?) -> Void) {
        guard page.window != nil, page.bounds.width >= 8, page.bounds.height >= 8 else { done(nil); return }
        let configuration = WKSnapshotConfiguration()
        let depth = max(8, chrome.mirrorDepth / ArcPageSheet.stretch), edge = chrome.inkEdge
        configuration.rect = edge == .top
            ? CGRect(x: 0, y: 0, width: page.bounds.width, height: min(page.bounds.height, depth))
            : CGRect(x: edge == .trailing ? max(0, page.bounds.width - depth) : 0, y: 0,
                     width: min(page.bounds.width, depth), height: page.bounds.height)
        configuration.snapshotWidth = edge == .top ? NSNumber(value: ArcGlassRead.rowCount * 4) : 8
        configuration.afterScreenUpdates = false
        let start = CACurrentMediaTime()
        page.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                self?.slowest = max(self?.slowest ?? 0, CACurrentMediaTime() - start)
                guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { done(nil); return }
                Task { @MainActor in done(await Task.detached(priority: .userInitiated) { Self.rows(of: cg, edge: edge) }.value) }
            }
        }
    }

    /// The mean color of each of `count` rows of `image`, top to bottom (the top edge: of its
    /// columns, left to right), as the blur would make it.
    static func rows(of image: NSImage, edge: PageEdge = .leading, count: Int = ArcGlassRead.rowCount) -> [ArcRGB]? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { rows(of: $0, edge: edge, count: count) }
    }

    nonisolated static func rows(of cg: CGImage, edge: PageEdge, count: Int = ArcGlassRead.rowCount) -> [ArcRGB]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let across = 4, width = edge == .top ? count : across, height = edge == .top ? across : count
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return (0..<count).map { row in
            ArcRGB.average((0..<across).map { n in
                let i = (edge == .top ? n * width + row : row * width + n) * 4
                return ArcRGB(CGFloat(bytes[i]) / 255, CGFloat(bytes[i + 1]) / 255, CGFloat(bytes[i + 2]) / 255)
            })
        }
    }
}
