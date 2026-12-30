import AppKit
import WebKit

/// Whether the page in front is light or dark, for the Vertical layout's flat chrome: a
/// light page gets the white chrome, a dark page the black one (`ArcPalette`), nothing
/// in between. Unknown (not measured yet, kite:// pages, empty tabs, private windows):
/// the chrome follows the color mode. The colorful sidebar has its own reader (`ArcPageInk`).
///
/// Where the answer comes from, cheapest first, nothing a page can see:
/// 1. WebKit's `themeColor` (the page's `<meta name="theme-color">`), observed (KVO)
///    on the web view of the page in front (in a split: the pane along the sidebar) only.
/// 2. Otherwise the strip of the rendered page next to the sidebar: one small `takeSnapshot`,
///    averaged on the CPU. Taken when a load finishes, on a switch to a tab not measured yet,
///    shortly after a same-document navigation and after a color-mode change; cached per tab
///    and URL.
/// A tab switch keeps the current look until the new one is known (no flash between).
@MainActor
final class ArcPageTone {
    private unowned let chrome: ArcChrome
    private var model: BrowserModel { chrome.model }
    /// The page in front is dark (nil: unknown, follow the color mode).
    private(set) var isDark: Bool?
    /// Measured top bands, per tab, for the URL they were taken on (nil: no usable sample).
    private var samples: [UUID: (url: URL, dark: Bool?, at: CFTimeInterval)] = [:]
    private weak var observed: WKWebView?
    private var observation: NSKeyValueObservation?
    /// The tab whose snapshot is in flight.
    private var pending: UUID?
    /// A same-document navigation's re-sample, once the page has redrawn.
    private var delayed: DispatchWorkItem?
    /// The last snapshot's time (request → answer), and how many were taken (tests).
    private(set) var lastSampleDuration: TimeInterval = 0
    private(set) var sampleCount = 0

    init(chrome: ArcChrome) { self.chrome = chrome }

    /// Pages that count: web pages (http(s), file, data) and Kite's Settings page so the
    /// sidebar matches Settings' colors too. Other kite:// pages and blank tabs follow the color mode.
    static func counts(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        if scheme == InternalPages.scheme { return url?.host?.lowercased() == "settings" }
        return scheme != "about"
    }

    // MARK: Events (ArcChrome)

    /// "Force dark mode" darkens the page in front.
    private(set) var darkWebsite = false

    private func updateWebsiteMode() {
        let scheme = chrome.inkTab?.url?.scheme?.lowercased()
        darkWebsite = WebsiteDarkMode.enabled && (scheme == "https" || scheme == "http")
    }

    func stop() {
        delayed?.cancel()
        observe(nil)
    }

    func tabChanged(_ tab: Tab, _ field: Tab.Field) {
        guard tab === chrome.inkTab, !model.isPrivate else { return }
        switch field {
        case .loading:
            observe(tab.webView)
            guard !tab.isLoading else { return }
            // A finished load (or reload) may have changed the page: sample it again.
            samples[tab.id] = nil
            update()
        case .url:
            updateWebsiteMode()
            // pushState / #fragment on the page in front: re-sample once it has redrawn.
            guard !tab.isLoading, tab.webView != nil else { return }
            delayed?.cancel()
            let asked = CACurrentMediaTime()
            let work = DispatchWorkItem { [weak self, weak tab] in
                MainActor.assumeIsolated {
                    guard let self, let tab, tab === self.chrome.inkTab else { return }
                    // A load that just finished sampled this URL already.
                    if let sample = self.samples[tab.id], sample.url == tab.url, sample.at >= asked { return }
                    self.samples[tab.id] = nil
                    self.update()
                }
            }
            delayed = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        default:
            break
        }
    }

    /// Light ⇄ dark mode: theme-color media queries and pages' own colors may change.
    func appearanceChanged() {
        samples.removeAll()
        update()
        // WebKit restyles the page in its next frame: sample again once settled.
        let id = chrome.inkTab?.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let id, self.chrome.inkTab?.id == id else { return }
                self.samples[id] = nil
                self.update()
            }
        }
    }

    /// Forgets closed tabs.
    func prune() {
        guard !samples.isEmpty else { return }
        let live = Set(model.allTabs.map(\.id))
        samples = samples.filter { live.contains($0.key) }
    }

    // MARK: Resolving

    /// Re-reads the selected tab's tone and applies it when it changed.
    func update() {
        updateWebsiteMode()
        guard !chrome.pageInk.isOn else {
            // The colorful sidebar reads the page itself; what it does not cover follows the color mode.
            observe(nil)
            isDark = nil
            return
        }
        // In a split: the pane along the sidebar, whichever pane has the focus.
        let tab = chrome.inkTab
        observe(model.isPrivate ? nil : tab?.webView)
        guard let next = resolve(tab) else { return }   // keep the current look until the sample is in
        guard next != isDark else { return }
        isDark = next
        chrome.applyPalette()
    }

    /// nil: still measuring; .some(nil): unknown, follow the color mode.
    private func resolve(_ tab: Tab?) -> Bool?? {
        guard !model.isPrivate, let tab, let webView = tab.webView, let url = tab.url, Self.counts(url) else { return .some(nil) }
        if darkWebsite { return .some(true) }
        if let theme = webView.themeColor, let dark = Self.isDark(theme) { return .some(dark) }
        if let sample = samples[tab.id], sample.url == url { return .some(sample.dark) }
        // Mid-load the page may still be blank: wait for the load to finish.
        if !tab.isLoading { sample(tab, url: url) }
        return nil
    }

    private func observe(_ webView: WKWebView?) {
        guard webView !== observed else { return }
        observed = webView
        observation = webView?.observe(\.themeColor, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    // MARK: Sampling the top band

    /// The part of the page right next to the sidebar: its left edge (the right edge with the
    /// sidebar on the right; 6 % of the width, at most 64 pt), top to bottom. Wider strips reached
    /// into the content column, so a bright picture or card in the middle of a dark page turned
    /// the sidebar bright.
    static func strip(_ bounds: NSRect, edge: PageEdge = .leading) -> CGRect {
        let width = max(8, min(bounds.width * 0.06, 64))
        return CGRect(x: edge == .trailing ? max(0, bounds.width - width) : 0, y: 0, width: width, height: bounds.height)
    }

    /// Column weights, left (next to the sidebar) to right: the nearest pixels count most.
    static let columnWeights: [Int] = [6, 4, 3, 2]

    /// The color most of a band is, weighted toward the sidebar: the weighted median by
    /// luminance, then the weighted mean of the pixels close to it. A small bright (or
    /// dark) part of the band can't pull the color its way, unlike a plain average.
    static func dominant(_ pixels: [(r: Int, g: Int, b: Int, weight: Int)]) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        guard !pixels.isEmpty else { return nil }
        func luma(_ p: (r: Int, g: Int, b: Int, weight: Int)) -> CGFloat {
            (0.299 * CGFloat(p.r) + 0.587 * CGFloat(p.g) + 0.114 * CGFloat(p.b)) / 255
        }
        let sorted = pixels.sorted { luma($0) < luma($1) }
        let total = sorted.reduce(0) { $0 + $1.weight }
        var running = 0, median = luma(sorted[0])
        for p in sorted { running += p.weight; if running * 2 >= total { median = luma(p); break } }
        var r = 0, g = 0, b = 0, n = 0
        for p in sorted where abs(luma(p) - median) <= 0.12 {
            r += p.r * p.weight; g += p.g * p.weight; b += p.b * p.weight; n += p.weight
        }
        guard n > 0 else { return nil }
        return (CGFloat(r) / CGFloat(n * 255), CGFloat(g) / CGFloat(n * 255), CGFloat(b) / CGFloat(n * 255))
    }

    private func sample(_ tab: Tab, url: URL) {
        guard pending != tab.id else { return }
        // Selected but not in the window yet: asked again once it is (`showSelectedTab`).
        if let webView = tab.webView, webView.window == nil { return }
        guard let webView = tab.webView, webView.bounds.width >= 8, webView.bounds.height >= 8 else {
            samples[tab.id] = (url, nil, CACurrentMediaTime())
            update()
            return
        }
        if PageFullscreen.shared.isActive(in: webView) || webView.fullscreenState != .notInFullscreen { return }
        pending = tab.id
        let configuration = WKSnapshotConfiguration()
        // WKWebView is flipped: y 0 is the top of the visible page. The strip next to the
        // sidebar decides (a bright picture in the middle of a dark page doesn't count).
        let edge = chrome.inkEdge
        configuration.rect = Self.strip(webView.bounds, edge: edge)
        configuration.snapshotWidth = 12
        let start = CACurrentMediaTime()
        webView.takeSnapshot(with: configuration) { [weak self, weak tab] image, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.pending == tab?.id { self.pending = nil }
                guard let tab else { return }
                let luminance = image.flatMap { Self.averageLuminance($0, edge: edge) }
                self.lastSampleDuration = CACurrentMediaTime() - start
                self.sampleCount += 1
                // The page moved on meanwhile: its next load or URL change samples again.
                guard tab.url == url else { return }
                self.samples[tab.id] = (url, luminance.map { $0 < 0.5 }, CACurrentMediaTime())
                if tab === self.chrome.inkTab { self.update() }
            }
        }
    }

    /// Luminance (0 black … 1 white) of what most of `image` is (`dominant`), composited on white as WebKit draws an empty page.
    static func averageLuminance(_ image: NSImage, edge: PageEdge = .leading) -> CGFloat? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = columnWeights.count, height = 16
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var samples: [(r: Int, g: Int, b: Int, weight: Int)] = []
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 4
            // The nearest column to the sidebar weighs most: the last one with the sidebar on the right.
            let weight = columnWeights[edge == .trailing ? width - 1 - x : x]
            samples.append((Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), weight))
        } }
        guard let color = dominant(samples) else { return nil }
        return 0.299 * color.r + 0.587 * color.g + 0.114 * color.b
    }

    /// A theme-color's tone (translucent ones composited on white); nil if it is (nearly) clear.
    static func isDark(_ color: NSColor) -> Bool? {
        guard let c = color.usingColorSpace(.sRGB), c.alphaComponent > 0.05 else { return nil }
        let a = c.alphaComponent
        let luminance = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
        return luminance * a + (1 - a) < 0.5
    }
}
