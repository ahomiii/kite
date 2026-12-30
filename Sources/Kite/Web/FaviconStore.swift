import AppKit
import ImageIO
import BlockerKit
import WebKit

/// Favicons per host: memory cache, then a small file on disk, then the network.
///
/// On disk an icon is its raw pixels (`<host>.rgba`: 32×32 premultiplied RGBA, sRGB,
/// 4,096 bytes, one disk block like the PNG it replaces). Tab strips, sidebars and
/// bookmark bars ask for every visible icon on the main thread while the window is
/// being built, and a PNG costs ~0.3 ms to open and decode there (plus ~30 ms once per
/// launch for ImageIO's PNG reader); the raw file costs ~0.04 ms. PNGs written by
/// older versions are still read, and rewritten as raw pixels when first used.
@MainActor
final class FaviconStore {
    static let shared = FaviconStore()
    private let memory = NSCache<NSString, NSImage>()
    private let folder = FaviconStore.storeFolder
    /// Made at the first fetch, not with the store (which the first window's tab rows create):
    /// an ephemeral configuration sets up its cookie storage and loads part of CFNetwork.
    private lazy var session: URLSession = {
        let configuration = FaviconStore.sessionConfiguration
        configuration.timeoutIntervalForRequest = 10
        configuration.httpMaximumConnectionsPerHost = 2
        // Icons are cached as files below; a second (URLCache) copy on disk and in
        // memory would only cost I/O and RAM.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
    }()

    // These requests run outside WebKit. Apply the same site check to
    // declared icons, prefetched icons and every redirect.
    nonisolated static func permits(_ icon: URL, from page: URL) -> Bool {
        guard icon.user == nil, icon.password == nil, let host = icon.host, let source = page.host,
              icon.scheme?.lowercased() == "https" || (icon.scheme?.lowercased() == "http" && page.scheme?.lowercased() == "http") else { return false }
        return SiteIdentity.registrableDomain(host) == SiteIdentity.registrableDomain(source)
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let page = response.url, let target = request.url, FaviconStore.permits(target, from: page) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    /// Icon requests are made by the app, outside WebKit's cookie rules: they carry
    /// and store no cookies or credentials (a tracker's icon URL would otherwise get a
    /// cookie jar of its own that "Clear browsing data" never empties).
    static var sessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        return configuration
    }
    /// Larger answers aren't icons (decoded in the app, so kept small).
    nonisolated static let maxIconBytes = 1 << 20

    /// Stored icons are `pixels`×`pixels`, shown at 16 pt.
    nonisolated static let pixels = 32
    nonisolated static let rawByteCount = pixels * pixels * 4
    nonisolated private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    nonisolated private static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    /// A 16 pt image over stored pixels (no decoding: the bytes are the bitmap).
    nonisolated static func image(rawPixels data: Data) -> NSImage? {
        guard data.count == rawByteCount, let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: pixels, height: pixels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixels * 4,
                                  space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 16, height: 16))
    }

    /// `image` scaled into the stored format.
    nonisolated static func rawPixels(of image: CGImage) -> Data? {
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                      space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return context.data.map { Data(bytes: $0, count: rawByteCount) }
    }

    init() {
        memory.countLimit = 300
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Hosts known to have no icon on disk: the omnibox, bookmarks bar and menus ask
    /// for many hosts on the main thread, and a miss would otherwise hit the disk
    /// every time. Cleared when an icon is saved.
    private var missing = Set<String>()

    func trimMemory() { memory.removeAllObjects(); missing.removeAll() }

    #if DEBUG
    /// Self-tests: where icons are stored.
    var folderForTesting: URL { folder }
    #endif

    /// Deletes every cached icon (Clear History).
    func clear() {
        Self.endReadAhead()
        memory.removeAllObjects()
        missing.removeAll()
        let folder = self.folder
        DispatchQueue.global(qos: .utility).async {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where ["rgba", "png"].contains(file.pathExtension) { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Cached icon for a URL's host, if any (memory or disk); never hits the network.
    func cachedIcon(for url: URL?) -> NSImage? {
        guard let host = Self.fileHost(url) else { return nil }
        if let image = memory.object(forKey: host as NSString) { return image }
        if missing.contains(host) { return nil }
        if let image = Self.ahead.take(host) {
            memory.setObject(image, forKey: host as NSString)
            return image
        }
        if Self.ahead.isKnownMissing(host) {
            if missing.count > 2000 { missing.removeAll() }
            missing.insert(host)
            return nil
        }
        let raw = folder.appendingPathComponent(host + ".rgba")
        if let pixels = try? Data(contentsOf: raw) {
            // A blank icon cached by an older version: gone, so the page's next load fetches a real one.
            if Self.isBlank(pixels) {
                try? FileManager.default.removeItem(at: raw)
            } else if let image = Self.image(rawPixels: pixels) {
                memory.setObject(image, forKey: host as NSString)
                return image
            }
        }
        // An icon saved by an older version: shown now, stored as raw pixels for next time.
        let png = folder.appendingPathComponent(host + ".png")
        // Asked about a file that isn't there, NSImage still builds ImageIO's list of readers
        // first (several ms once per launch, while the first window's tab rows are made).
        guard FileManager.default.fileExists(atPath: png.path), let image = NSImage(contentsOf: png) else {
            if missing.count > 2000 { missing.removeAll() }
            missing.insert(host)
            return nil
        }
        image.size = NSSize(width: 16, height: 16)
        memory.setObject(image, forKey: host as NSString)
        DispatchQueue.global(qos: .utility).async {
            guard let source = CGImageSourceCreateWithURL(png as CFURL, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil), let pixels = Self.rawPixels(of: decoded),
                  (try? pixels.write(to: raw, options: .atomic)) != nil else { return }
            try? FileManager.default.removeItem(at: png)
        }
        return image
    }

    // MARK: Read ahead at launch

    /// Icons of the restored tabs, read while AppKit starts (`SessionStore.prefetch`): the first
    /// window asks for one per tab on the main thread while it is being built.
    private final class Ahead: @unchecked Sendable {
        private let lock = NSLock()
        private var images: [String: NSImage] = [:]
        private var diskFiles: Set<String>?
        private var open = true
        func setDiskFiles(_ files: Set<String>) { lock.withLock { if open { diskFiles = files } } }
        /// Icons were stored after the folder was listed: the listing no longer says what is missing.
        func forgetDiskFiles() { lock.withLock { diskFiles = nil } }
        func isKnownMissing(_ host: String) -> Bool {
            lock.withLock {
                guard open, let diskFiles else { return false }
                return !diskFiles.contains(host + ".rgba") && !diskFiles.contains(host + ".png")
            }
        }
        func add(_ image: NSImage, _ host: String) { lock.withLock { if open { images[host] = image } } }
        func take(_ host: String) -> NSImage? { lock.withLock { images.removeValue(forKey: host) } }
        func close() { lock.withLock { open = false; images = [:]; diskFiles = nil } }
    }
    nonisolated private static let ahead = Ahead()

    /// Off the main thread. Only whole, current-format icons: `cachedIcon` deals with the rest.
    nonisolated static func readAhead(_ pages: [URL]) {
        let folder = storeFolder
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let diskFiles = Set(entries)
        ahead.setDiskFiles(diskFiles)
        var seen = Set<String>()
        for page in pages {
            guard let host = fileHost(page), seen.insert(host).inserted, seen.count <= 300,
                  diskFiles.contains(host + ".rgba"),
                  let data = try? Data(contentsOf: folder.appendingPathComponent(host + ".rgba")), !isBlank(data),
                  let image = image(rawPixels: data) else { continue }
            ahead.add(image, host)
        }
    }

    /// Launch is over, or the icons were cleared: what nobody asked for goes.
    nonisolated static func endReadAhead() { ahead.close() }

    /// The host as a safe file name (web pages only).
    nonisolated private static func fileHost(_ url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), !host.isEmpty, !host.contains("/"), !host.hasPrefix(".") else { return nil }
        return host
    }

    func load(for tab: Tab, webView: WKWebView) {
        guard !tab.isPrivate, let url = webView.url, url.user == nil, url.password == nil, let host = Self.fileHost(url) else { return }
        if let cached = cachedIcon(for: url) { tab.favicon = cached; return }
        // Ask the page for its best icon; fall back to /favicon.ico.
        let script = """
        (() => { const l = [...document.querySelectorAll('link[rel~="icon"],link[rel="apple-touch-icon"],link[rel="shortcut icon"]')];
          const svg = e => /svg/i.test(e.type || '') || /\\.svg($|[?#])/i.test(e.href || '');
          const fits = e => { try { return !e.media || matchMedia(e.media).matches; } catch (_) { return true; } };
          const score = e => { const s = parseInt((e.sizes && e.sizes.value) || '0') || 16; return Math.abs(s - 32) + (e.rel.includes('apple') ? 8 : 0) + (svg(e) ? 20 : 0); };
          const m = l.filter(fits); m.sort((a, b) => score(a) - score(b)); return m.length ? m[0].href : null; })()
        """
        // In Kite's isolated world: the page can't replace the DOM methods it uses.
        webView.evaluateJavaScript(script, in: nil, in: FeatureWorld.world) { [weak self, weak tab] outcome in
            let result = try? outcome.get()
            MainActor.assumeIsolated {
                guard let tab, tab.webView === webView, webView.url == url else { return }
                // Only http(s) icons: never file:, data: blobs of any size, or other schemes.
                let declared = (result as? String).flatMap(URL.init(string:)).flatMap { icon -> URL? in
                    guard Self.permits(icon, from: url) else { return nil }
                    return icon
                }
                let iconURL = declared ?? URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL
                guard let self, let iconURL else { return }
                // The declared icon unusable (unreadable, or blank: an SVG coloured by CSS the
                // macOS renderer ignores, like ChatGPT's): the site's /favicon.ico instead.
                let fallback = declared == nil ? nil : URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL
                let apply: @MainActor (NSImage) -> Void = { [weak tab, weak webView] image in
                    guard let tab, let webView, tab.webView === webView, Self.fileHost(webView.url) == host else { return }
                    tab.favicon = image
                }
                var failure: (@MainActor @Sendable () -> Void)?
                if let fallback {
                    failure = { FaviconStore.shared.fetch(fallback, host: host, completion: apply) }
                }
                self.fetch(iconURL, host: host, completion: apply, failure: failure)
            }
        }
    }

    // MARK: Icons of pages not opened yet (imported bookmarks and favorites)

    nonisolated private static var storeFolder: URL { AppPaths.caches.appendingPathComponent("Favicons", isDirectory: true) }

    /// Whether an icon for `host` is on disk (any thread).
    nonisolated static func hasStoredIcon(host: String) -> Bool {
        let folder = storeFolder
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(host + ".rgba").path)
            || FileManager.default.fileExists(atPath: folder.appendingPathComponent(host + ".png").path)
    }

    /// Stores an icon read from another browser (any thread). Call `iconsImported()` after.
    nonisolated static func storeImported(_ data: Data, host: String) -> Bool {
        guard data.count <= maxIconBytes, !host.isEmpty, !host.contains("/"), !host.hasPrefix("."),
              let pixels = normalized(data) else { return false }
        try? FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        return (try? pixels.write(to: storeFolder.appendingPathComponent(host + ".rgba"), options: .atomic)) != nil
    }

    /// Hosts remembered as having no icon may have one now (also those the launch's
    /// read-ahead found no file for: it listed the folder before these were stored).
    func iconsImported() {
        Self.ahead.forgetDiskFiles()
        missing.removeAll()
    }

    /// The icon of a page that isn't open: the site's /favicon.ico, else the icon its home
    /// page declares. Nothing is called when neither is found.
    func prefetch(_ url: URL, completion: @escaping @MainActor (NSImage) -> Void) {
        guard let host = Self.fileHost(url), url.user == nil, url.password == nil,
              let ico = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL,
              let home = URL(string: "/", relativeTo: url)?.absoluteURL else { return }
        fetch(ico, host: host, completion: completion) { [weak self] in
            guard let self else { return }
            let session = self.session
            Task.detached(priority: .utility) {
                guard let icon = await Self.declaredIcon(home, session: session) else { return }
                await MainActor.run { FaviconStore.shared.fetch(icon, host: host, completion: completion) }
            }
        }
    }

    /// The best `<link rel=icon>` of a page's first 256 KB (http(s) only).
    nonisolated private static func declaredIcon(_ page: URL, session: URLSession) async -> URL? {
        guard let (bytes, _) = try? await session.bytes(from: page) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= 256 << 10 { bytes.task.cancel(); break }
            }
        } catch { if data.isEmpty { return nil } }
        let html = String(decoding: data, as: UTF8.self)
        guard let tag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive) else { return nil }
        func attribute(_ name: String, _ tag: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive),
                  let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
            for group in 1...3 { if let range = Range(match.range(at: group), in: tag) { return String(tag[range]) } }
            return nil
        }
        var candidates: [(score: Int, url: URL)] = []
        for match in tag.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let link = String(html[range])
            guard let rel = attribute("rel", link)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                  let href = attribute("href", link), let url = URL(string: href, relativeTo: page)?.absoluteURL,
                  Self.permits(url, from: page) else { continue }
            let size = attribute("sizes", link).flatMap { Int($0.lowercased().split(separator: "x").first ?? "") } ?? 16
            let svg = attribute("type", link)?.lowercased().contains("svg") == true || url.pathExtension.lowercased() == "svg"
            candidates.append((abs(min(max(size, 0), 4096) - 32) + (rel.contains("apple") ? 8 : 0) + (svg ? 20 : 0), url))
        }
        return candidates.min { $0.score < $1.score }?.url
    }

    /// Inspect dimensions before decoding. A byte limit alone does not bound
    /// decoded memory. Prefer the representation closest to the tab icon size.
    nonisolated static func normalized(_ data: Data) -> Data? {
        guard data.count <= maxIconBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.microsoft.ico", "com.compuserve.gif", "org.webmproject.webp", "public.webp", "public.heic", "public.avif"].contains(type)
        else { return nil }
        var best: (index: Int, distance: Int)?
        for i in 0..<min(CGImageSourceGetCount(source), 32) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...2048).contains(w), (1...2048).contains(h) else { continue }
            let distance = abs(max(w, h) - pixels)
            if distance < (best?.distance ?? Int.max) { best = (i, distance) }
            if distance == 0 { break }
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceThumbnailMaxPixelSize: pixels * 2]
        guard let best, let image = CGImageSourceCreateThumbnailAtIndex(source, best.index, options as CFDictionary),
              let raw = rawPixels(of: image), !isBlank(raw) else { return nil }
        return raw
    }

    /// Raw pixels with nothing visible (every alpha under 16 of 255): an icon that rendered
    /// empty, e.g. an SVG whose colour comes from a `<style>` the macOS renderer ignores.
    nonisolated static func isBlank(_ raw: Data) -> Bool {
        raw.withUnsafeBytes { bytes in
            stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] < 16 }
        }
    }

    private func fetch(_ url: URL, host: String, completion: @escaping @MainActor (NSImage) -> Void,
                       failure: (@MainActor @Sendable () -> Void)? = nil) {
        let folder = self.folder
        let session = self.session
        Task.detached(priority: .utility) {
            func fail() { if let failure { DispatchQueue.main.async { MainActor.assumeIsolated { failure() } } } }
            // Read at most `maxIconBytes`: a page's icon URL may answer with an endless
            // or huge body, which a data task would hold in memory in full.
            guard let (bytes, response) = try? await session.bytes(from: url),
                  response.expectedContentLength <= Int64(FaviconStore.maxIconBytes) else { fail(); return }
            var data = Data()
            do {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > FaviconStore.maxIconBytes { bytes.task.cancel(); fail(); return }
                }
            } catch { fail(); return }
            // Normalized to 32×32 raw pixels: one disk block, nothing to decode when shown.
            guard let pixels = Self.normalized(data), let small = Self.image(rawPixels: pixels) else { fail(); return }
            try? pixels.write(to: folder.appendingPathComponent(host + ".rgba"), options: .atomic)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(host + ".png"))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    FaviconStore.shared.memory.setObject(small, forKey: host as NSString)
                    FaviconStore.shared.missing.remove(host)
                    completion(small)
                }
            }
        }
    }
}
