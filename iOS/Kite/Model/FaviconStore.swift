import UIKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// Site icons per host: a memory LRU (NSCache), then a small PNG on disk (Caches/Favicons),
/// then the network. Icons are fetched after a page finished loading (the page's
/// apple-touch-icon / link rel=icon, found by a small script in WebKit's isolated
/// client world, else /favicon.ico), downscaled to `maxPixels` off the main thread
/// and stored once. Private tabs never fetch: they only get icons already cached.
/// Ported from the Mac app's FaviconStore (Sources/Kite/Web/FaviconStore.swift).
@MainActor
final class FaviconStore {
    static let shared = FaviconStore(folder: BrowserData.isUnitTestRun ? nil
                                     : BrowserData.cachesDirectory.appendingPathComponent("Favicons", isDirectory: true))

    /// Stored size: big enough for a start-page tile (60 pt @3x would be 180; tiles draw
    /// the icon at ~40 pt, list rows at 28 pt), small enough to stay ~5–15 KB per site.
    nonisolated static let maxPixels = 120
    /// Larger answers aren't icons.
    nonisolated static let maxIconBytes = 1 << 20

    private let folder: URL?
    private let memory = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "kite.favicons", qos: .utility)
    /// Hosts with no icon on disk (this session): lists ask for many hosts, a miss must
    /// not hit the disk every time. Cleared when an icon is saved.
    private var missingOnDisk = Set<String>()
    /// Hosts whose network fallback was tried this session.
    private var triedNetwork = Set<String>()
    private var waiting: [String: [(UIImage?) -> Void]] = [:]
    /// Made at the first download (not at launch, where the start page's first icon lookup
    /// creates the store: a URLSession costs a few ms on the main thread).
    private(set) lazy var session: URLSession = injectedSession ?? URLSession(configuration: FaviconStore.sessionConfiguration)
    private let injectedSession: URLSession?

    /// Icon requests are the app's, outside WebKit's cookie rules: no cookies, no
    /// credentials, no URL cache (the icon file below is the cache).
    nonisolated static var sessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.waitsForConnectivity = false
        return configuration
    }

    init(folder: URL?, session: URLSession? = nil) {
        self.folder = folder
        injectedSession = session
        memory.countLimit = 200
        memory.totalCostLimit = 6 << 20
    }

    func trimMemory() {
        memory.removeAllObjects()
        missingOnDisk.removeAll()
    }

    /// Deletes every cached icon (Clear History, all time).
    func clear() {
        memory.removeAllObjects()
        missingOnDisk.removeAll()
        triedNetwork.removeAll()
        guard let folder else { return }
        queue.async { try? FileManager.default.removeItem(at: folder) }
    }

    /// The host as a safe file name (web pages only).
    nonisolated static func fileHost(_ url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var host = url.host?.lowercased(), !host.isEmpty, !host.contains("/"), !host.hasPrefix(".") else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    private func file(_ host: String) -> URL? { folder?.appendingPathComponent(host + ".png") }

    // MARK: Lookup

    /// The icon in memory, if any (never touches the disk or the network).
    func cachedIcon(for url: URL?) -> UIImage? {
        guard let host = Self.fileHost(url) else { return nil }
        return memory.object(forKey: host as NSString)
    }

    /// The site's icon: memory (completion runs now), else disk, else — once per
    /// session per host — the site's root icons from the network. `completion` runs
    /// exactly once, on the main thread; nil means none (show a letter tile).
    func icon(for url: URL, fetch: Bool = true, completion: @escaping (UIImage?) -> Void) {
        guard let host = Self.fileHost(url) else { completion(nil); return }
        if let image = memory.object(forKey: host as NSString) { completion(image); return }
        let noDisk = missingOnDisk.contains(host)
        if noDisk && (!fetch || triedNetwork.contains(host)) { completion(nil); return }
        if waiting[host] != nil { waiting[host]?.append(completion); return }
        waiting[host] = [completion]
        guard !noDisk, let file = file(host) else { networkFallback(url, host: host, fetch: fetch); return }
        queue.async {
            let image = (try? Data(contentsOf: file)).flatMap { Self.decode($0, maxPixels: Self.maxPixels) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let image {
                        self.remember(image, host: host)
                        self.finish(host, image)
                    } else {
                        self.missingOnDisk.insert(host)
                        self.networkFallback(url, host: host, fetch: fetch)
                    }
                }
            }
        }
    }

    private func networkFallback(_ url: URL, host: String, fetch: Bool) {
        guard fetch, !triedNetwork.contains(host), let scheme = url.scheme else { finish(host, nil); return }
        triedNetwork.insert(host)
        let base = "\(scheme)://\(url.host ?? host)"
        let candidates = ["/apple-touch-icon.png", "/favicon.ico"].compactMap { URL(string: base + $0) }
        download(candidates, host: host) { [weak self] image in self?.finish(host, image) }
    }

    private func finish(_ host: String, _ image: UIImage?) {
        let callbacks = waiting.removeValue(forKey: host) ?? []
        for callback in callbacks { callback(image) }
    }

    private func remember(_ image: UIImage, host: String) {
        let pixels = Int(image.size.width * image.scale * image.size.height * image.scale) * 4
        memory.setObject(image, forKey: host as NSString, cost: pixels)
    }

    // MARK: After a page load

    /// The page's best icon candidates, largest first (apple-touch-icon, sized icons),
    /// http(s) only (no data: blobs of any size, no SVG, which ImageIO can't read).
    nonisolated static let iconScript = """
    (() => { const out = [];
      for (const l of document.querySelectorAll('link[rel~="icon"],link[rel~="apple-touch-icon"],link[rel~="apple-touch-icon-precomposed"],link[rel="shortcut icon"]')) {
        const h = l.href || ''; if (!/^https?:/.test(h) || /\\.svg(\\?|$)/i.test(h) || (l.type || '').includes('svg')) continue;
        const s = parseInt(((l.sizes && l.sizes.value) || '').split(/[x ]/i)[0]) || (l.rel.includes('apple') ? 180 : 16);
        out.push([s >= 64 && s <= 512 ? 1000 - Math.abs(s - 180) : s, h]);
      }
      out.sort((a, b) => b[0] - a[0]); return out.slice(0, 3).map(x => x[1]); })()
    """

    /// Called when a (normal) tab finished loading: cached icon now, else fetch.
    func load(for tab: Tab) {
        guard !tab.isPrivate, let webView = tab.webView, let url = webView.url ?? tab.url, let host = Self.fileHost(url) else { return }
        if let image = memory.object(forKey: host as NSString) { tab.favicon = image; return }
        // On disk: shown without the network. Refreshed at most once a week (the file's date).
        if let file = file(host), !missingOnDisk.contains(host) {
            queue.async {
                let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
                let fresh = (attributes?[.modificationDate] as? Date).map { Date().timeIntervalSince($0) < 7 * 86400 } ?? false
                let image = fresh ? (try? Data(contentsOf: file)).flatMap { Self.decode($0, maxPixels: Self.maxPixels) } : nil
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let image {
                            self.remember(image, host: host)
                            if tab.url.flatMap(Self.fileHost) == host { tab.favicon = image }
                        } else {
                            self.fetchFromPage(tab: tab, webView: webView, pageURL: url, host: host)
                        }
                    }
                }
            }
            return
        }
        fetchFromPage(tab: tab, webView: webView, pageURL: url, host: host)
    }

    private func fetchFromPage(tab: Tab, webView: WKWebView, pageURL: URL, host: String) {
        // In the isolated client world: the page can't replace the DOM methods used.
        webView.evaluateJavaScript(Self.iconScript, in: nil, in: .defaultClient) { [weak self, weak tab] outcome in
            MainActor.assumeIsolated {
                guard let self else { return }
                let declared = ((try? outcome.get()) as? [String] ?? []).compactMap(URL.init(string:))
                let fallback = URL(string: "\(pageURL.scheme ?? "https")://\(pageURL.host ?? host)/favicon.ico")
                let candidates = declared + [fallback].compactMap { $0 }
                self.triedNetwork.insert(host)
                self.download(candidates, host: host) { image in
                    guard let image, let tab, !tab.isPrivate, tab.url.flatMap(Self.fileHost) == host else { return }
                    tab.favicon = image
                }
            }
        }
    }

    /// Tries `candidates` in order; stores and returns the first that decodes.
    private func download(_ candidates: [URL], host: String, completion: @escaping @MainActor (UIImage?) -> Void) {
        guard let url = candidates.first else { completion(nil); return }
        let rest = Array(candidates.dropFirst())
        let file = file(host)
        let task = session.dataTask(with: url) { data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
            var image: UIImage?
            if ok, let data, data.count <= Self.maxIconBytes, let small = Self.downscaledPNG(data, maxPixels: Self.maxPixels) {
                image = Self.decode(small, maxPixels: Self.maxPixels)
                if image != nil, let file {
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? small.write(to: file, options: .atomic)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let image else { self.download(rest, host: host, completion: completion); return }
                    self.missingOnDisk.remove(host)
                    self.remember(image, host: host)
                    completion(image)
                }
            }
        }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    // MARK: Images (any thread)

    /// The image in `data` (PNG, ICO, JPEG, GIF, WebP…) scaled to fit `maxPixels`, as PNG.
    /// The largest representation of an .ico is used. nil: not an image, or too small
    /// to be a real icon (1×1 tracking pixels).
    nonisolated static func downscaledPNG(_ data: Data, maxPixels: Int) -> Data? {
        guard let image = thumbnail(data, maxPixels: maxPixels), image.width >= 8, image.height >= 8 else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    nonisolated static func thumbnail(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // An .ico holds several sizes: the largest one is the best to scale down.
        var best = 0, bestWidth = 0
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
            if width > bestWidth { best = index; bestWidth = width }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, best, options as CFDictionary)
    }

    /// A decoded, display-ready image (decoding happens here, not on the main thread).
    nonisolated static func decode(_ data: Data, maxPixels: Int) -> UIImage? {
        guard let image = thumbnail(data, maxPixels: maxPixels) else { return nil }
        return UIImage(cgImage: image, scale: 3, orientation: .up)
    }

    /// Waits for queued disk work (tests).
    func flush() { queue.sync {} }
}

/// The letter tile lists show for a site without an icon (Kite style: the first
/// letter of the site on a soft tint derived from the host).
@MainActor
enum LetterTile {
    private static let palette: [UInt32] = [0x434FCF, 0x5B6B8C, 0x2E9E6B, 0xC2532E, 0x8B5CF6, 0x0E7490, 0xB45309, 0xBE185D]

    static func color(for host: String) -> UIColor {
        var hash: UInt32 = 5381
        for byte in host.utf8 { hash = (hash &* 33) ^ UInt32(byte) }
        return Design.rgb(palette[Int(hash % UInt32(palette.count))])
    }

    static func letter(for url: URL?, title: String) -> String {
        let host = url.map(URLText.host) ?? ""
        let source = host.isEmpty ? title : host
        return source.first.map { String($0).uppercased() } ?? "•"
    }
}
