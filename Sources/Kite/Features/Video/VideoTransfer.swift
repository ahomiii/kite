import CryptoKit
import Foundation
import WebKit

/// Metadata and in-flight work belong to one tab and one committed document.
@MainActor
final class VideoInspectionCache {
    struct Preview {
        let page: URL
        let source: VideoSource
        let asset: VideoAsset
    }

    private(set) var document = UUID()
    private var preview: Preview?
    func prepared(for page: URL) -> Preview? {
        preview?.page == page ? preview : nil
    }

    private struct Key: Hashable {
        let page: URL
        let source: VideoSource.CacheKey
        let cookies: SHA256Digest
    }

    private struct Entry {
        let assets: [VideoAsset]
        let storedAt: Date
    }

    private final class Flight {
        let task: Task<[VideoAsset], Error>
        var waiters = Set<UUID>()
        init(_ task: Task<[VideoAsset], Error>) { self.task = task }
    }

    private var entries: [Key: Entry] = [:]
    private var flights: [Key: Flight] = [:]
    /// Hidden-player captures per embed (or page) URL, shared by preparation and the picker.
    private var probes: [URL: Task<VideoEmbedProbe.Result, Error>] = [:]
    private var watchLookup: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    private var warmingKey: Key?

    func reset() {
        document = UUID()
        preview = nil
        watchLookup?.cancel()
        watchLookup = nil
        preparation?.cancel()
        preparation = nil
        warming?.cancel()
        warming = nil
        warmingKey = nil
        for flight in flights.values { flight.task.cancel() }
        flights.removeAll()
        entries.removeAll()
        for probe in probes.values { probe.cancel() }
        probes.removeAll()
    }

    /// The player document to start out of sight, when this source has no stream yet.
    private static func probeTarget(_ source: VideoSource, page: URL) -> URL? {
        guard !source.protected, !source.live, source.blob == nil, source.capturedKind == nil,
              source.publishedLink != true, source.documentOnly == true,
              source.sniffedFallbacks?.isEmpty != false, source.fallbackLocations?.isEmpty != false,
              source.locations.count == 1, let url = source.locations.first?.url,
              VideoSource.allowed(url, from: page), watchSource(url) == nil,
              !VideoTransfer.isDedicatedExtractorSite(url) else { return nil }
        return url
    }

    /// Starts (or joins) the hidden player for `url` and returns its streams.
    private func probe(_ url: URL, alternates: [URL] = [], page: URL, web: WKWebView) async throws -> VideoEmbedProbe.Result {
        let task: Task<VideoEmbedProbe.Result, Error>
        if let running = probes[url] { task = running }
        else {
            let store = web.configuration.websiteDataStore
            let servers = [url] + alternates.filter { $0 != url && $0 != page && VideoSource.allowed($0, from: page) }
            task = Task {
                url == page
                    ? try await VideoEmbedProbe.capture(.page, page: page, store: store, timeout: 15)
                    : try await VideoEmbedProbe.captureFirst(servers, page: page, store: store, timeout: 45)
            }
            probes[url] = task
        }
        do {
            return try await task.value
        } catch {
            // A failed start may succeed once the site's scripts are warm; let a later request retry.
            if probes[url] == task { probes.removeValue(forKey: url) }
            throw error
        }
    }

    /// A source whose streams came from its player started out of sight.
    private func probed(_ source: VideoSource, page: URL, url: URL) async throws -> VideoSource? {
        guard let web = source.webView, web.url == page else { return nil }
        let result = try await probe(url, alternates: source.alternateEmbeds ?? [], page: page, web: web)
        try Task.checkCancellation()
        guard !result.candidates.isEmpty, web.url == page else { return nil }
        var started = source
        started.embedPlaceholder = nil
        started.sniffedFallbacks = result.candidates
        if url != page, let title = result.title { started.title = title }
        return started
    }

    /// `startsPagePlayer`: when nothing else finds the video, load the page itself out of
    /// sight and press its player (only on request: it is a second copy of the page).
    func inspect(source: VideoSource, page: URL, cookies: String, httpCookies: [HTTPCookie],
                 startsPagePlayer: Bool = true) async throws -> [VideoAsset] {
        if VideoPolicy.blocks(source, page: page) { throw VideoError(VideoPolicy.youTubeMessage) }
        // A click-to-play embed: start its player out of sight first (the site's
        // extractor-less page has no stream address until the player runs).
        if source.locations.first?.url != page, let target = Self.probeTarget(source, page: page) {
            var probeError: Error?
            do {
                if let started = try await probed(source, page: page, url: target) {
                    return try await resolveCached(source: started, page: page, cookies: cookies, httpCookies: httpCookies)
                }
            } catch {
                try Task.checkCancellation()
                probeError = error
            }
            do {
                return try await resolveCached(source: source, page: page, cookies: cookies, httpCookies: httpCookies)
            } catch {
                try Task.checkCancellation()
                if let probeError, Self.isFinal(probeError) { throw probeError }
                throw error
            }
        }
        if source.documentOnly == true, !source.protected, !source.live, source.blob == nil,
           source.locations.count == 1, source.locations.first?.url == page, source.frameURL == page,
           let watch = Self.watchSource(page) {
            do {
                let jar = VideoTransfer.cookieJar(page: page, cookies: httpCookies)
                return try await resolveCached(source: watch, page: page, cookies: jar, httpCookies: httpCookies)
            } catch {
                try Task.checkCancellation()
                guard source.sniffedFallbacks?.isEmpty == false || source.fallbackLocations?.isEmpty == false else { throw error }
                var alternatives = source
                alternatives.locations = [] // The watch-page extractor already tried this address.
                return try await resolveCached(source: alternatives, page: page, cookies: cookies, httpCookies: httpCookies)
            }
        }
        do {
            return try await resolveCached(source: source, page: page, cookies: cookies, httpCookies: httpCookies)
        } catch {
            try Task.checkCancellation()
            // A custom player on the page itself that waits for a click.
            guard startsPagePlayer, !Self.isFinal(error), source.locations.first?.url == page, source.frameURL == page,
                  Self.probeTarget(source, page: page) != nil,
                  let started = try? await probed(source, page: page, url: page) else { throw error }
            var alternatives = started
            alternatives.locations = []   // the extractor already tried the page address
            alternatives.fallbackLocations = nil
            return try await resolveCached(source: alternatives, page: page, cookies: cookies, httpCookies: httpCookies)
        }
    }

    private static func isFinal(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("copy protect") || message.contains("is live")
    }

    /// The watch URL identifies the video even before the site's JavaScript creates its player.
    private static func watchSource(_ url: URL) -> VideoSource? {
        let path = url.pathComponents
        let host = url.host?.lowercased() ?? ""
        let dailymotion = (host == "dailymotion.com" || host.hasSuffix(".dailymotion.com")) && path.count == 3 && path[1] == "video"
        guard dailymotion || VideoPolicy.sites.contains(where: { $0.isWatchPage(url) }) else { return nil }
        return VideoSource(locations: [.init(url: url, height: nil)], protected: false, live: false,
                           playing: false, documentOnly: true, frameURL: url)
    }

    func prepareWatchPage(in tab: Tab) {
        guard tab.owner?.selectedTab === tab, tab.agentClient == nil, let web = tab.webView,
              let page = web.url, VideoSource.webURL(page), let source = Self.watchSource(page) else { return }
        watchLookup = Task {
            let stored = await VideoTransfer.pageCookies(web, page: page)
            guard !Task.isCancelled, tab.owner?.selectedTab === tab, web.url == page else { return }
            let jar = VideoTransfer.cookieJar(page: page, cookies: stored)
            guard let asset = try? await resolveCached(source: source, page: page, cookies: jar, httpCookies: stored).first,
                  !Task.isCancelled, preview == nil, web.url == page, tab.owner?.selectedTab === tab else { return }
            preview = Preview(page: page, source: source, asset: asset)
        }
    }

    private func resolveCached(source: VideoSource, page: URL, cookies: String, httpCookies: [HTTPCookie]) async throws -> [VideoAsset] {
        try Task.checkCancellation()
        func resolve() async throws -> [VideoAsset] {
            let transfer = try VideoTransfer(page: page, cookies: cookies, httpCookies: httpCookies, referer: source.frameURL)
            defer { transfer.clean() }
            return try await transfer.inspect(source)
        }
        // A fresh DOM scan checks protection and the current blob lease before reusing any metadata.
        if source.protected || source.live || source.blob != nil { return try await resolve() }
        let key = Key(page: page, source: source.cacheKey, cookies: SHA256.hash(data: Data(cookies.utf8)))
        if let hit = entries[key], Date().timeIntervalSince(hit.storedAt) < 300 { return hit.assets }
        let flight: Flight
        if let existing = flights[key] { flight = existing }
        else {
            flight = Flight(Task { try await resolve() })
            flights[key] = flight
        }
        let waiter = UUID()
        flight.waiters.insert(waiter)
        defer { if flights[key] === flight { flights.removeValue(forKey: key) } }
        let assets = try await withTaskCancellationHandler {
            try await flight.task.value
        } onCancel: {
            Task { @MainActor in
                flight.waiters.remove(waiter)
                if flight.waiters.isEmpty && self.flights[key] === flight {
                    self.flights.removeValue(forKey: key)
                    flight.task.cancel()
                }
            }
        }
        if flights[key] === flight && !flight.task.isCancelled {
            if entries.count >= 8, let oldest = entries.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
                entries.removeValue(forKey: oldest)
            }
            entries[key] = Entry(assets: assets, storedAt: Date())
        }
        try Task.checkCancellation()
        return assets
    }

    func prewarm(tab: Tab, mediaChanged: Bool = false) {
        guard let web = tab.webView, let page = web.url, VideoSource.webURL(page),
              tab.owner?.selectedTab === tab, tab.agentClient == nil else { return }
        if mediaChanged { preview = nil }
        preparation?.cancel()
        preparation = Task { [weak tab, weak web] in
            // Coalesce metadata, playback and manifest events from multiple frames.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let web, web.url == page,
                  let tab, tab.owner?.selectedTab === tab else { return }
            async let cookieLookup = VideoTransfer.pageCookies(web, page: page)
            guard let source = try? await VideoSource.onPage(web, page: page).first else { return }
            if source.protected || source.live || source.blob != nil {
                if !Task.isCancelled {
                    self.preview = nil
                    self.watchLookup?.cancel()
                    self.warmingKey = nil
                    self.warming?.cancel()
                }
                return
            }
            let stored = await cookieLookup
            guard !Task.isCancelled, web.url == page, tab.owner?.selectedTab === tab else { return }
            let jar = VideoTransfer.cookieJar(pages: source.cookieContextURLs(page: page), cookies: stored)
            let key = Key(page: page, source: source.cacheKey, cookies: SHA256.hash(data: Data(jar.utf8)))
            guard self.warmingKey != key else { return }
            self.warming?.cancel()
            self.warmingKey = key
            self.warming = Task {
                defer { if self.warmingKey == key { self.warmingKey = nil } }
                guard let asset = try? await self.inspect(source: source, page: page, cookies: jar, httpCookies: stored,
                                                          startsPagePlayer: false).first,
                      !Task.isCancelled, self.warmingKey == key, web.url == page else { return }
                self.preview = Preview(page: page, source: source, asset: asset)
            }
        }
    }
}

/// One helper workspace per operation, including the cookie jar, intermediate
/// tracks and extractor state. Nothing here is shared between windows or profiles.
@MainActor
final class VideoTransfer {
    enum ProgressUpdate: Sendable {
        case downloading(completed: Int64, total: Int64)
        case processing(stage: String, fraction: Double?)
    }

    let directory: URL
    private let helpers: URL
    private let page: URL
    private let refererURL: URL
    private let cookiesText: String
    private let httpCookies: [HTTPCookie]
    private var running: Process?
    private var terminationObserver: NSObjectProtocol?

    static var browserUserAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(MediaCompat.applicationName)"
    }

    /// The User-Agent of the Chromium tab that showed a page (`pageCookies`): Kite's requests for that page's video
    /// look like the tab's own. Pages of WebKit tabs use `browserUserAgent`.
    private static var pageUserAgents: [URL: String] = [:]
    private lazy var userAgent: String = Self.pageUserAgents[page] ?? Self.browserUserAgent

    /// The cookies of the tab showing `page`, from its engine (WebKit's store, or the Chromium profile through
    /// DevTools); for a Chromium tab also remembers its User-Agent for `page`.
    static func pageCookies(_ web: WKWebView, page: URL) async -> [HTTPCookie] {
        if let chromium = web as? ChromiumWebView {
            if pageUserAgents[page] == nil, let agent = await chromium.engineUserAgent() {
                if pageUserAgents.count > 32 { pageUserAgents.removeAll() }
                pageUserAgents[page] = agent
            }
            return await chromium.profileCookies()
        }
        return await web.kiteAllCookies()
    }

    init(page: URL, cookies: String, httpCookies: [HTTPCookie] = [], referer: URL? = nil) throws {
        self.page = page
        self.refererURL = referer ?? page
        self.cookiesText = cookies
        self.httpCookies = httpCookies
        guard let resources = Bundle.main.resourceURL else { throw VideoError("The video tools are missing from this copy of Kite.") }
        helpers = resources.appendingPathComponent("VideoTools", isDirectory: true)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KiteVideo-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let jar = directory.appendingPathComponent("cookies.txt")
            try cookies.write(to: jar, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jar.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(); self?.clean() }
        }
    }

    /// Narrow first-party cookies to the page host (or its exact registrable site
    /// when the cookie itself is a domain cookie like `.youtube.com`). The helper
    /// applies path, expiry and Secure restrictions on every request, including redirects.
    static func cookieJar(page: URL, cookies: [HTTPCookie]) -> String {
        cookieJar(pages: [page], cookies: cookies)
    }

    /// Build a Netscape cookie jar covering the top page, embedded player frame,
    /// and media CDN hosts. Each cookie is strictly scoped to its matching host/site
    /// and checked for Secure and expiry rules.
    static func cookieJar(pages: [URL], cookies: [HTTPCookie]) -> String {
        var lines = Set<String>()
        var seenHosts = Set<String>()
        for page in pages {
            guard let host = page.host?.lowercased(), seenHosts.insert(host + "|" + (page.scheme?.lowercased() ?? "")).inserted else { continue }
            let pageSite = BlockerBridge.site(for: host).lowercased()
            let isHTTPS = page.scheme?.lowercased() == "https"
            for cookie in cookies {
                let domain = cookie.domain.lowercased()
                let matches = domain == host || (domain.hasPrefix(".") && (host == String(domain.dropFirst()) || host.hasSuffix(domain)))
                guard matches, !cookie.isSecure || isHTTPS,
                      cookie.expiresDate.map({ $0 > Date() }) ?? true else { continue }
                let isFirstPartySiteDomain = domain.hasPrefix(".") && String(domain.dropFirst()) == pageSite && pageSite.contains(".")
                let jarDomain = isFirstPartySiteDomain ? domain : host
                let includeSubdomains = isFirstPartySiteDomain ? "TRUE" : "FALSE"
                let fields = [jarDomain, includeSubdomains, cookie.path, cookie.isSecure ? "TRUE" : "FALSE",
                              String(Int(cookie.expiresDate?.timeIntervalSince1970 ?? 0)), cookie.name, cookie.value]
                guard fields.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { continue }
                let line = fields.joined(separator: "\t")
                lines.insert(line)
            }
        }
        return (["# Netscape HTTP Cookie File"] + lines.sorted()).joined(separator: "\n") + "\n"
    }

    /// Sites where yt-dlp's dedicated extractor unlocks multi-format / 4K / metadata
    /// selection better than inspecting a single active playback manifest.
    static func isDedicatedExtractorSite(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let site = BlockerBridge.site(for: host).lowercased()
        let dedicated: Set<String> = [
            "vimeo.com", "dailymotion.com", "dai.ly",
            "twitch.tv", "reddit.com", "redd.it", "x.com", "twitter.com",
            "tiktok.com", "instagram.com", "facebook.com", "fb.watch",
            "bilibili.com", "soundcloud.com", "bandcamp.com", "ted.com",
            "archive.org", "rumble.com", "odysee.com", "loom.com",
            "streamable.com", "kick.com", "wikimedia.org", "wikipedia.org"
        ]
        return dedicated.contains(site) || dedicated.contains(host)
            || VideoPolicy.sites.contains { $0.hasDedicatedExtractor(url) }
    }

    private static func originString(for url: URL) -> String {
        URLComponents(url: url, resolvingAgainstBaseURL: false).flatMap {
            var origin = URLComponents(); origin.scheme = $0.scheme; origin.host = $0.host; origin.port = $0.port; origin.path = "/"
            return origin.url?.absoluteString
        } ?? ""
    }

    private var extractorArgs: [String] {
        // Public builds run yt-dlp without any JavaScript runtime; a private build's sites may add one.
        let runtime = VideoPolicy.sites.flatMap { $0.extractorArguments(helpers: helpers) }
        var args = ["--ignore-config", "--no-exec", "--no-plugin-dirs", "--no-cache-dir", "--no-remote-components", "--no-js-runtimes"]
            + runtime + [
                    "--no-playlist", "--playlist-end", "32", "--no-warnings", "--socket-timeout", "15", "--retries", "2",
                    "--abort-on-unavailable-fragments", "--ffmpeg-location", helpers.path,
                    "--user-agent", userAgent,
                    "--cookies", directory.appendingPathComponent("cookies.txt").path,
                    "--referer", Self.originString(for: refererURL)]
        if let origin = URLComponents(url: refererURL, resolvingAgainstBaseURL: false).flatMap({ c -> String? in
            guard let s = c.scheme, let h = c.host else { return nil }
            return c.port.map { "\(s)://\(h):\($0)" } ?? "\(s)://\(h)"
        }), !origin.isEmpty {
            args += ["--add-header", "Origin:\(origin)"]
        }
        return args
    }

    func inspect(_ source: VideoSource) async throws -> [VideoAsset] {
        if VideoPolicy.blocks(source) { throw VideoError(VideoPolicy.youTubeMessage) }
        if source.protected { throw VideoError("This player uses copy protection. Its video cannot be saved.") }
        if source.live { throw VideoError("This video is live. Try again when a recording is available.") }
        if let blob = source.blob {
            let blobReady: Bool
            if blob.size > 0 { blobReady = true } else { blobReady = try await blob.available() }
            if blobReady {
                let variant = VideoAsset.Variant(blob: blob, metadata: Data(), height: source.objectHeight,
                                                 heights: [source.objectHeight].compactMap { $0 }, audioRates: [],
                                                 hasVideo: true, hasAudio: true, duration: nil, formats: [])
                return [VideoAsset(title: source.title ?? "Video", variants: [variant])]
            }
            if blob.ownsURL { throw VideoError("The player released its media file. Reopen Download video to select the current file.") }
        }

        let primary = source.locations.filter { VideoSource.allowed($0.url, from: page) }
        let title = source.title ?? "Video"

        // 1. Directly surfaced stream from VideoSniffer (HLS / DASH / progressive):
        // inspect natively first (zero Python startup, uses inline manifest + Safari TLS + frame headers).
        if let kind = source.capturedKind, let firstLoc = primary.first {
            let ctx = VideoNativeContext(
                pageURL: page,
                frameURL: source.frameURL ?? page,
                userAgent: userAgent,
                extraHeaders: source.capturedHeaders ?? [:],
                capturedFrom: firstLoc.url,
                cookies: httpCookies,
                webView: source.webView,
                frameInfo: source.frameInfo
            )
            do {
                if kind == "hls-master" || kind == "hls-media" {
                    let asset = try await VideoNativeEngine.inspectHLS(url: firstLoc.url, inlineManifest: source.inlineManifest, title: title, context: ctx)
                    return [asset]
                } else if kind == "dash" {
                    let asset = try await VideoNativeEngine.inspectDASH(url: firstLoc.url, inlineManifest: source.inlineManifest, title: title, context: ctx)
                    return [asset]
                } else if kind == "video" {
                    let asset = try await VideoNativeEngine.inspectDirect(locations: primary, title: title, context: ctx)
                    return [asset]
                }
            } catch {
                try Task.checkCancellation()
                let msg = error.localizedDescription.lowercased()
                if msg.contains("copy protection") || msg.contains("is live") { throw error }
                // Fall through to yt-dlp for exotic formats.
            }
        }

        // 2. On non-extractor sites (custom players, embedded HLS/DASH iframes),
        // prefer real-time sniffed manifests immediately over running yt-dlp on raw HTML.
        let sniffed = (source.sniffedFallbacks ?? []).filter { VideoSource.allowed($0.url, from: page) }
        var triedSniffed = false
        if source.documentOnly == true, !sniffed.isEmpty,
           let firstPrimary = primary.first, !Self.isDedicatedExtractorSite(firstPrimary.url) {
            triedSniffed = true
            let (nativeAssets, nativeErr) = try await inspectSniffedCandidates(sniffed, fallbackTitle: title)
            if !nativeAssets.isEmpty { return nativeAssets }
            if let nativeErr {
                let msg = nativeErr.localizedDescription.lowercased()
                if msg.contains("copy protection") || msg.contains("is live") { throw nativeErr }
            }
        }

        // 2b. Direct manifest URL on a <video src="...m3u8|mpd"> (non-published):
        // try native Swift parser first (50x faster than spawning yt-dlp, with Safari TLS + frame headers).
        if source.documentOnly != true && source.publishedLink != true && source.capturedKind == nil,
           primary.count == 1, let directURL = primary.first?.url {
            let pathExt = directURL.pathExtension.lowercased()
            if pathExt == "m3u8" || pathExt == "mpd" {
                let ctx = VideoNativeContext(
                    pageURL: page, frameURL: source.frameURL ?? page,
                    userAgent: userAgent, extraHeaders: source.capturedHeaders ?? [:],
                    capturedFrom: directURL, cookies: httpCookies,
                    webView: source.webView, frameInfo: source.frameInfo
                )
                do {
                    if pathExt == "m3u8" {
                        return [try await VideoNativeEngine.inspectHLS(url: directURL, title: title, context: ctx)]
                    } else {
                        return [try await VideoNativeEngine.inspectDASH(url: directURL, title: title, context: ctx)]
                    }
                } catch {
                    try Task.checkCancellation()
                    let msg = error.localizedDescription.lowercased()
                    if msg.contains("copy protection") || msg.contains("is live") { throw error }
                    // Fall through to yt-dlp for exotic manifests.
                }
            }
        }

        // A loaded HTML video already provides the rendition height and the presence of sound.
        if primary.count == 1, let location = primary.first, location.height != nil, let audio = source.loadedAudio,
           ["mp4", "m4v", "mov", "webm", "ogv"].contains(location.url.pathExtension.lowercased()) {
            let context = VideoNativeContext(pageURL: page, frameURL: source.frameURL, userAgent: userAgent,
                                             cookies: httpCookies, webView: source.webView, frameInfo: source.frameInfo)
            if let asset = try? await VideoNativeEngine.inspectDirect(locations: primary, title: title, context: context, loadedAudio: audio) {
                return [asset]
            }
            try Task.checkCancellation()
        }

        // 3. Primary yt-dlp inspection (handles YouTube, Vimeo, Dailymotion, Twitch, etc. + direct links).
        let (assets, lastError) = try await inspectLocations(primary, source: source)
        if !assets.isEmpty { return assets }

        // 4. Fallback A: real-time sniffed streams (if yt-dlp failed on a watch page or embed).
        var fallbackError: Error?
        if !triedSniffed && !sniffed.isEmpty {
            let (nativeAssets, err) = try await inspectSniffedCandidates(sniffed, fallbackTitle: title)
            if !nativeAssets.isEmpty { return nativeAssets }
            fallbackError = err
        }

        // 5. Fallback B: resource-timing manifest URLs (try native engine first, then yt-dlp).
        let fallbacks = (source.fallbackLocations ?? []).filter { VideoSource.allowed($0.url, from: page) }
        if !fallbacks.isEmpty {
            for fb in fallbacks {
                let ctx = VideoNativeContext(
                    pageURL: page, frameURL: source.frameURL ?? page,
                    userAgent: userAgent, cookies: httpCookies,
                    webView: source.webView, frameInfo: source.frameInfo
                )
                let path = fb.url.path.lowercased()
                if path.hasSuffix(".mpd") || fb.url.absoluteString.lowercased().contains("mpd") {
                    if let asset = try? await VideoNativeEngine.inspectDASH(url: fb.url, title: title, context: ctx) { return [asset] }
                } else {
                    if let asset = try? await VideoNativeEngine.inspectHLS(url: fb.url, title: title, context: ctx) { return [asset] }
                }
            }
            let (fallbackAssets, ytErr) = try await inspectLocations(fallbacks, source: source, allowMerge: false)
            if !fallbackAssets.isEmpty { return fallbackAssets }
            fallbackError = fallbackError ?? ytErr
        }

        // 6. Fallback C: direct <video src="..."> where yt-dlp failed (e.g. TLS fingerprint,
        // Referer/Origin check, extensionless HLS/DASH URL, or frame-bound session).
        if source.documentOnly != true && source.publishedLink != true && !primary.isEmpty {
            let ctx = VideoNativeContext(
                pageURL: page, frameURL: source.frameURL ?? page,
                userAgent: userAgent, extraHeaders: source.capturedHeaders ?? [:],
                capturedFrom: primary.first?.url, cookies: httpCookies,
                webView: source.webView, frameInfo: source.frameInfo
            )
            if primary.count == 1 {
                let url = primary[0].url
                let lower = url.absoluteString.lowercased()
                if lower.contains(".m3u8") || lower.contains("format=m3u8") {
                    if let asset = try? await VideoNativeEngine.inspectHLS(url: url, title: title, context: ctx) { return [asset] }
                } else if lower.contains(".mpd") || lower.contains("format=mpd") {
                    if let asset = try? await VideoNativeEngine.inspectDASH(url: url, title: title, context: ctx) { return [asset] }
                }
            }
            if let asset = try? await VideoNativeEngine.inspectDirect(locations: primary, title: title, context: ctx) {
                return [asset]
            }
        }

        if let fallbackError {
            let msg = fallbackError.localizedDescription.lowercased()
            if msg.contains("copy protection") || msg.contains("is live") { throw fallbackError }
        }
        if source.embedPlaceholder == true {
            throw VideoError("This player did not start its video. Play it on the page, then reopen Download video.")
        }
        throw lastError ?? fallbackError ?? VideoError("No downloadable video was found. The player may use a protected or browser-only stream.")
    }

    private func inspectSniffedCandidates(_ candidates: [VideoSource.SniffedCandidate], fallbackTitle: String) async throws -> ([VideoAsset], Error?) {
        var lastError: Error?
        for candidate in candidates {
            try Task.checkCancellation()
            if candidate.isDRM {
                lastError = VideoError("This player uses copy protection. Its video cannot be saved.")
                continue
            }
            if candidate.isLive {
                lastError = VideoError("This video is live. Try again when a recording is available.")
                continue
            }
            let ctx = VideoNativeContext(
                pageURL: page,
                frameURL: candidate.frameURL,
                userAgent: userAgent,
                extraHeaders: candidate.headers ?? [:],
                capturedFrom: candidate.url,
                cookies: httpCookies,
                webView: candidate.webView,
                frameInfo: candidate.frameInfo
            )
            ctx.keepAlive = candidate.keepAlive
            do {
                if candidate.kind == "hls-master" || candidate.kind == "hls-media" {
                    let asset = try await VideoNativeEngine.inspectHLS(url: candidate.url, inlineManifest: candidate.manifest, title: fallbackTitle, context: ctx)
                    return ([asset], nil)
                } else if candidate.kind == "dash" {
                    let asset = try await VideoNativeEngine.inspectDASH(url: candidate.url, inlineManifest: candidate.manifest, title: fallbackTitle, context: ctx)
                    return ([asset], nil)
                } else if candidate.kind == "video" {
                    let asset = try await VideoNativeEngine.inspectDirect(locations: [.init(url: candidate.url, height: nil)], title: fallbackTitle, context: ctx)
                    return ([asset], nil)
                }
            } catch {
                try Task.checkCancellation()
                lastError = error
                // If native parsing couldn't handle this manifest dialect, try yt-dlp on the URL.
                let msg = error.localizedDescription.lowercased()
                if !msg.contains("copy protection") && !msg.contains("is live") {
                    let subCookies = Self.cookieJar(pages: [page, candidate.frameURL, candidate.url], cookies: httpCookies)
                    if let sub = try? VideoTransfer(page: page, cookies: subCookies, httpCookies: httpCookies, referer: candidate.frameURL) {
                        defer { sub.clean() }
                        let synthetic = VideoSource(title: fallbackTitle, locations: [.init(url: candidate.url, height: nil)],
                                                    protected: false, live: false, playing: false)
                        if let found = try? await sub.inspectSingle(.init(url: candidate.url, height: nil), source: synthetic), !found.isEmpty {
                            return (found, nil)
                        }
                    }
                }
            }
        }
        return ([], lastError)
    }

    private func inspectLocations(_ locations: [VideoSource.Location], source: VideoSource, allowMerge: Bool = true) async throws -> ([VideoAsset], Error?) {
        guard !locations.isEmpty else { return ([], nil) }
        if locations.count == 1 {
            do {
                let found = try await inspectSingle(locations[0], source: source)
                return (found, nil)
            } catch {
                try Task.checkCancellation()
                return ([], error)
            }
        }
        // Multiple <source> alternatives on one player: inspect in parallel in isolated workspaces.
        let page = self.page
        let cookies = self.cookiesText
        let rawCookies = self.httpCookies
        let ref = self.refererURL
        var indexed: [(Int, [VideoAsset])] = []
        var lastError: Error?
        await withTaskGroup(of: (Int, Result<[VideoAsset], Error>).self) { group in
            for (index, location) in locations.enumerated() {
                group.addTask { @MainActor in
                    do {
                        let sub = try VideoTransfer(page: page, cookies: cookies, httpCookies: rawCookies, referer: ref)
                        defer { sub.clean() }
                        return (index, .success(try await sub.inspectSingle(location, source: source)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            for await (index, outcome) in group {
                switch outcome {
                case .success(let batch): indexed.append((index, batch))
                case .failure(let error): lastError = error
                }
            }
        }
        try Task.checkCancellation()
        indexed.sort { $0.0 < $1.0 }
        var assets: [VideoAsset] = []
        for (_, batch) in indexed {
            for asset in batch {
                if allowMerge, batch.count == 1, locations.count > 1, assets.count == 1 {
                    assets[0].variants += asset.variants
                } else {
                    assets.append(asset)
                }
            }
        }
        return (assets, lastError)
    }

    private func inspectSingle(_ location: VideoSource.Location, source: VideoSource) async throws -> [VideoAsset] {
        let extractors = source.publishedLink == true ? ["--use-extractors", "generic"] : []
        // A quicker first look that a private build's site may offer; the full probe follows if it finds nothing.
        let fastArgs = source.publishedLink == true ? [] : VideoPolicy.sites.flatMap { $0.fastProbeArguments(for: location.url) }

        func probe(extraArgs: [String]) async throws -> [VideoAsset] {
            let output = try await run("yt-dlp", extractorArgs + extractors + extraArgs + ["--dump-single-json", "--skip-download", "--", location.url.absoluteString], timeout: 60)
            guard let info = try JSONSerialization.jsonObject(with: output) as? [String: Any] else { return [] }
            if source.publishedLink == true {
                let resolved = info["webpage_url"] as? String ?? location.url.absoluteString
                let manifest = (info["formats"] as? [[String: Any]])?.contains { $0["manifest_url"] as? String == resolved } == true
                guard info["extractor_key"] as? String == "Generic", info["entries"] == nil,
                      info["direct"] as? Bool == true || manifest else {
                    throw VideoError("The published link did not return the selected media file.")
                }
            }
            let entries = info["entries"] as? [[String: Any]] ?? [info]
            var found: [VideoAsset] = []
            for entry in entries {
                guard let asset = try VideoAsset.read(entry, fallback: entries.count == 1 && source.documentOnly != true ? source.title : nil, height: location.height, page: page) else { continue }
                found.append(asset)
            }
            return found
        }

        if !fastArgs.isEmpty {
            let fast = (try? await probe(extraArgs: fastArgs)) ?? []
            if !fast.isEmpty { return fast }
            try Task.checkCancellation()
        }
        return try await probe(extraArgs: [])
    }

    func save(_ asset: VideoAsset, tracks: VideoTracks, quality: Int?, format: VideoFormat, isPrivate: Bool,
              destinationFolder: URL = AppPaths.downloads, exactDestination: URL? = nil,
              progress: @escaping @MainActor (ProgressUpdate) -> Void) async throws -> URL {
        guard let variant = asset.bestVariant(for: tracks, quality: quality) else { throw VideoError("This track or quality is unavailable.") }
        let inputs: [URL]
        if let blob = variant.blob {
            let input = directory.appendingPathComponent("source.media")
            try await blob.save(to: input) { done, total in
                progress(.downloading(completed: done, total: total))
            }
            inputs = [input]
        } else if let nativePlan = variant.nativePlan {
            inputs = try await VideoNativeEngine.download(
                plan: nativePlan, tracks: tracks, quality: quality, format: format,
                directory: directory, progress: progress
            )
        } else {
            let estimatedDownload = variant.downloadEstimateBytes(for: tracks, quality: quality, format: format)
            let input = try await download(variant, tracks: tracks, quality: quality, format: format, estimatedTotal: estimatedDownload, progress: progress)
            inputs = [input]
        }
        var videoPick: (fileIndex: Int, stream: Probe.Stream)?
        var audioPick: (fileIndex: Int, stream: Probe.Stream)?
        var probedDuration: Double?
        for (fileIndex, fileURL) in inputs.enumerated() {
            let probed = try await probe(fileURL)
            if probedDuration == nil { probedDuration = probed.format.durationSeconds }
            if videoPick == nil, let v = probed.streams.first(where: { $0.type == "video" && $0.isMedia }) {
                videoPick = (fileIndex, v)
            }
            if audioPick == nil, let a = probed.streams.first(where: { $0.type == "audio" && $0.isMedia }) {
                audioPick = (fileIndex, a)
            }
        }
        guard tracks == .audio || videoPick != nil else { throw VideoError("This source has no video track.") }
        guard tracks != .audio || audioPick != nil else { throw VideoError("This video has no sound track.") }
        let selected: [(fileIndex: Int, stream: Probe.Stream)] = [
            tracks == .audio ? nil : videoPick,
            tracks == .video ? nil : audioPick
        ].compactMap { $0 }
        let maps = selected.flatMap { ["-map", "\($0.fileIndex):\($0.stream.index)"] }
        let videoCodec = videoPick?.stream.codec ?? ""
        let audioCodec = audioPick?.stream.codec ?? ""
        let (ext, codecs) = format.output(tracks: tracks, video: videoCodec, audio: audioCodec, height: videoPick?.stream.height ?? quality)
        let transcodes = format.needsTranscode(tracks: tracks, video: videoCodec, audio: audioCodec)
        let totalDuration = probedDuration ?? variant.duration
        progress(.processing(stage: transcodes ? "Converting…" : "Finalizing…", fraction: transcodes ? 0 : nil))
        let output = directory.appendingPathComponent("finished." + ext)
        var ffmpegArgs = ["-v", "error", "-nostdin", "-nostats"]
        if transcodes { ffmpegArgs += ["-progress", "pipe:1"] }
        ffmpegArgs += ["-xerror", "-abort_on", "empty_output+empty_output_stream"]
        for file in inputs {
            ffmpegArgs += ["-protocol_whitelist", "file", "-i", file.path]
        }
        ffmpegArgs += maps
        ffmpegArgs += ["-map_metadata", "-1", "-map_metadata:s", "-1", "-map_chapters", "-1"]
        ffmpegArgs += codecs
        if ["mp4", "mov", "m4a"].contains(ext) { ffmpegArgs += ["-movflags", "+faststart"] }
        ffmpegArgs.append(output.path)
        var onFFmpegLine: (@MainActor (String) -> Void)? = nil
        if transcodes {
            onFFmpegLine = { @MainActor line in
                guard let totalDuration, totalDuration > 0 else { return }
                let prefix = "out_time_us="
                guard line.hasPrefix(prefix), let us = Double(line.dropFirst(prefix.count)), us >= 0 else { return }
                let fraction = min(0.99, max(0, (us / 1_000_000.0) / totalDuration))
                let pct = Int((fraction * 100).rounded())
                progress(.processing(stage: "Converting… \(pct)%", fraction: fraction))
            }
        }
        do {
            _ = try await run("ffmpeg", ffmpegArgs, onLine: onFFmpegLine)
        } catch is NonMonotonicTimestamp where !transcodes {
            // Some otherwise valid files repeat the first decoding timestamp. FFmpeg
            // can repair the container timestamps while copying the original packets.
            ffmpegArgs.removeAll { $0 == "-xerror" }
            _ = try await run("ffmpeg", ["-y"] + ffmpegArgs)
            let errors = directory.appendingPathComponent("error.log")
            if try errors.resourceValues(forKeys: [.fileSizeKey]).fileSize != 0 {
                throw VideoError("The source contains media errors and could not be saved.")
            }
        }
        let finished = try await probe(output)
        guard finished.matchesExtension(ext), finished.streams.allSatisfy(\.isMedia),
              finished.streams.map(\.type) == selected.map(\.stream.type) else {
            throw VideoError("The finished file did not match the selected media format or tracks.")
        }
        try Task.checkCancellation()
        // The Downloads volume may differ from the temp volume. Stage there and
        // publish with an exclusive rename so simultaneous saves never overwrite.
        let page = self.page
        let publish = Task.detached(priority: .userInitiated) {
            let fm = FileManager.default, folder = exactDestination?.deletingLastPathComponent() ?? destinationFolder
            let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
            defer { try? fm.removeItem(at: stage) }
            let staged = stage.appendingPathComponent(output.lastPathComponent)
            try fm.moveItem(at: output, to: staged)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            DownloadManager.quarantine(staged, source: page, isPrivate: isPrivate)
            guard getxattr(staged.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 else {
                throw VideoError("macOS could not mark this file as a download. The file was discarded.")
            }
            if let exactDestination {
                if fm.fileExists(atPath: exactDestination.path) {
                    _ = try fm.replaceItemAt(exactDestination, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: exactDestination)
                }
                return exactDestination
            }
            let base = DownloadManager.safeFilename(asset.title.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ":", with: " "))
            var n = 1
            while true {
                try Task.checkCancellation()
                let filename = base + (n == 1 ? "" : " \(n)") + "." + ext
                let dest = folder.appendingPathComponent(filename)
                if renamex_np(staged.path, dest.path, UInt32(RENAME_EXCL)) == 0 { return dest }
                let error = errno
                guard error == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
                n += 1
            }
        }
        return try await withTaskCancellationHandler { try await publish.value } onCancel: { publish.cancel() }
    }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            let index: Int
            let type: String?
            let codec: String?
            let width, height, channels: Int?
            let sample_rate: String?
            let disposition: [String: Int]?
            enum CodingKeys: String, CodingKey { case index, type = "codec_type", codec = "codec_name", width, height, channels, sample_rate, disposition }
            var isMedia: Bool {
                guard let codec, !codec.isEmpty, codec != "unknown", disposition?["attached_pic"] != 1 else { return false }
                if type == "video" { return (width ?? 0) > 0 && (height ?? 0) > 0 }
                return type == "audio" && (channels ?? 0) > 0 && (Int(sample_rate ?? "") ?? 0) > 0
            }
        }
        struct Container: Decodable {
            let format_name: String
            let duration: String?
            var durationSeconds: Double? { duration.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        }
        let streams: [Stream]
        let format: Container

        func matchesExtension(_ ext: String) -> Bool {
            let family: String
            switch ext {
            case "mp4", "mov", "m4a": family = "mov"
            case "mkv", "mka": family = "matroska"
            case "ogg", "mp3", "wav", "flac": family = ext
            default: return false
            }
            return format.format_name.split(separator: ",").contains(Substring(family))
        }
    }

    private func probe(_ file: URL) async throws -> Probe {
        var st = stat()
        guard lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else {
            throw VideoError("The download did not produce a regular, nonempty media file.")
        }
        let data = try await run("ffprobe", ["-v", "error", "-protocol_whitelist", "file", "-show_entries",
                                              "format=format_name,duration:stream=index,codec_type,codec_name,width,height,channels,sample_rate:stream_disposition=attached_pic",
                                              "-of", "json", file.path], timeout: 30)
        do {
            return try JSONDecoder().decode(Probe.self, from: data)
        } catch {
            throw VideoError("The downloaded file did not contain readable media metadata.")
        }
    }

    private static func parseByteCount(_ text: Substring) -> Int64? {
        if let int = Int64(text), int >= 0 { return int }
        if let dbl = Double(text), dbl >= 0 { return Int64(exactly: dbl.rounded()) }
        return nil
    }

    private func download(_ variant: VideoAsset.Variant, tracks: VideoTracks, quality: Int?, format: VideoFormat,
                          estimatedTotal: Int64, progress: @escaping @MainActor (ProgressUpdate) -> Void) async throws -> URL {
        let info = directory.appendingPathComponent("selected.json")
        try variant.metadata.write(to: info)
        let selector = variant.formatSelector(for: tracks, quality: quality, format: format)

        var receivedByFormat: [String: Int64] = [:]
        var totalByFormat: [String: Int64] = [:]

        _ = try await run("yt-dlp", extractorArgs + [
            "--load-info-json", info.path, "--format", selector, "--downloader", "native",
            "--concurrent-fragments", "4",
            "--fixup", "never", "--merge-output-format", "mkv", "--output", "source.%(ext)s",
            "--quiet", "--progress", "--newline", "--progress-delta", "0.2",
            "--progress-template", "download:bytes %(progress.downloaded_bytes)s %(progress.total_bytes,progress.total_bytes_estimate)s %(progress.status)s %(info.format_id)s"
        ], onLine: { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 5, fields[0] == "bytes", let bytes = Self.parseByteCount(fields[1]) else { return }
            let id = String(fields[4])
            receivedByFormat[id] = max(receivedByFormat[id] ?? 0, bytes)
            if let total = Self.parseByteCount(fields[2]), total > 0 { totalByFormat[id] = total }
            // A finished track's measured length supersedes any earlier estimate.
            if fields[3] == "finished" { totalByFormat[id] = receivedByFormat[id] }
            func sum(_ counts: [String: Int64]) -> Int64 {
                counts.values.reduce(0) { partial, count in
                    let (result, overflow) = partial.addingReportingOverflow(count)
                    return overflow ? Int64.max : result
                }
            }
            let received = sum(receivedByFormat)
            let hasEstimate = estimatedTotal > received || totalByFormat[id] != nil
            let total = hasEstimate ? max(estimatedTotal, sum(totalByFormat), received) : 0
            progress(.downloading(completed: received, total: total))
        })
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let completed = files.filter { $0.deletingPathExtension().lastPathComponent == "source" && $0.pathExtension != "part" }
        guard completed.count == 1, let input = completed.first else {
            throw VideoError("The site did not return a complete media file.")
        }
        return input
    }

    func clean() {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver); self.terminationObserver = nil }
        try? FileManager.default.removeItem(at: directory)
    }

    private func stop() {
        guard let running, running.isRunning else { return }
        let pid = running.processIdentifier
        // Foundation starts the child in its own process group on macOS. Include
        // its muxer in cancellation, without signalling Kite's own process group.
        if getpgid(pid) == pid { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
    }

    private struct NonMonotonicTimestamp: LocalizedError {
        var errorDescription: String? { "The source contains inconsistent media timestamps." }
    }

    private func run(_ tool: String, _ args: [String], timeout: UInt64? = nil, onLine: (@MainActor (String) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        if tool == "yt-dlp", VideoPolicy.blocks(arguments: args) { throw VideoError(VideoPolicy.youTubeMessage) }
        let process = Process(), pipe = Pipe()
        process.executableURL = helpers.appendingPathComponent(tool)
        process.currentDirectoryURL = directory
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "TMPDIR": directory.path, "LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        let log = directory.appendingPathComponent("error.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        process.standardError = errors
        try process.run()
        running = process
        var expired = false
        let watchdog = timeout.map { seconds in
            Task { @MainActor in
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
                guard self.running === process, process.isRunning else { return }
                expired = true
                self.stop()
            }
        }
        defer { watchdog?.cancel(); running = nil }
        let result = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                var out = Data(), overflow = false, lines = Data()
                let reader = pipe.fileHandleForReading
                // A counted FileHandle read can wait for 64 KiB or EOF on a pipe.
                // availableData wakes for the bytes the child has actually flushed.
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    if let onLine {
                        lines.append(chunk)
                        while let end = lines.firstIndex(of: 10) {
                            let line = String(decoding: lines[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
                            if !line.isEmpty { await onLine(line) }
                            lines.removeSubrange(...end)
                        }
                        if lines.count > 65536 { lines.removeAll() }
                    } else if out.count + chunk.count <= 32 * 1024 * 1024 && !overflow { out.append(chunk) }
                    else { overflow = true }
                }
                if let onLine, !lines.isEmpty {
                    let line = String(decoding: lines, as: UTF8.self).trimmingCharacters(in: .newlines)
                    if !line.isEmpty { await onLine(line) }
                }
                process.waitUntilExit()
                return (out, overflow, process.terminationStatus)
            }.value
        } onCancel: { Task { @MainActor in self.stop() } }
        try Task.checkCancellation()
        if expired { throw VideoError("The media inspection timed out. Try opening the picker again.") }
        guard !result.1 else { throw VideoError("This page returned too many media formats to inspect.") }
        guard result.2 == 0 else {
            let handle = try? FileHandle(forReadingFrom: log)
            defer { try? handle?.close() }
            let message = String(decoding: (try? handle?.read(upToCount: 16384)) ?? Data(), as: UTF8.self).lowercased()
            if tool == "ffmpeg", message.contains("non-monotonic dts") { throw NonMonotonicTimestamp() }
            if message.contains("drm") { throw VideoError("This video uses copy protection and cannot be saved.") }
            if message.contains("logged-in") || message.contains("login required") || message.contains("sign in") { throw VideoError("The site requires a signed-in session for this video.") }
            if message.contains("403") || message.contains("401") { throw VideoError("The site declined the download. Check your access and reopen Download video.") }
            if tool != "yt-dlp" { throw VideoError("Kite could not read or save the selected media tracks.") }
            throw VideoError("No downloadable file was available for this selection. The site may restrict downloads or the link may have expired.")
        }
        return result.0
    }
}

/// Public builds never save videos from YouTube: its player's signature scrambling counts as a copy
/// protection in the EU, and Kite does not get around it. The public source has no code that would:
/// it only refuses YouTube addresses, everywhere a video could come from and on every yt-dlp call.
///
/// `sites` is the one extension point for video sites that are not part of this source. It is empty
/// unless a private build adds them (docs/personal-overlay.md): `KITE_PERSONAL=1 scripts/build-app.sh`
/// copies an overlay from outside this repository into `Sources/Kite/Personal/` (git-ignored) and
/// defines `KITE_PERSONAL`, which links its `PersonalVideoSites.all` here. Public releases
/// (`scripts/publish-release.sh`) refuse that flag.
enum VideoPolicy {
    #if KITE_PERSONAL
    static let sites: [VideoSiteSupport] = PersonalVideoSites.all
    #else
    static let sites: [VideoSiteSupport] = []
    #endif
    static let youTubeMessage = "Kite doesn’t save videos from YouTube."

    /// Title elements of the added sites, for the page scan in `VideoSource.onPage`.
    static var titleSelectors: [[String: Any]] {
        sites.compactMap { site in site.titleSelectors.map { ["host": $0.hostPattern, "selectors": $0.selectors] } }
    }

    static func isYouTubeHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let sites = ["youtube.com", "youtu.be", "youtube-nocookie.com", "googlevideo.com", "youtube.googleapis.com", "youtubekids.com"]
        return sites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// A refused address no added site takes over.
    static func refuses(_ url: URL) -> Bool {
        isYouTubeHost(url) && !sites.contains { $0.allows(url) }
    }

    /// Whether any address this source could be saved from is refused.
    static func blocks(_ source: VideoSource, page: URL? = nil) -> Bool {
        var urls = source.locations.map(\.url) + (source.fallbackLocations ?? []).map(\.url) + (source.alternateEmbeds ?? [])
        urls += (source.sniffedFallbacks ?? []).flatMap { [$0.url, $0.frameURL] }
        if let frame = source.frameURL { urls.append(frame) }
        if let page { urls.append(page) }
        return urls.contains(where: refuses)
    }

    /// A last check on every yt-dlp call: no argument may name a refused address.
    static func blocks(arguments: [String]) -> Bool {
        arguments.contains { arg in
            guard arg.contains("://") || arg.contains("youtu") else { return false }
            if let url = URL(string: arg), url.host != nil { return refuses(url) }
            let text = arg.lowercased()
            let named = text.contains("youtube.com") || text.contains("youtu.be") || text.contains("googlevideo.com")
            return named && !sites.contains { $0.allowsArgument(arg) }
        }
    }
}

/// A video site that a build adds beyond the public source (see `VideoPolicy.sites`). Every
/// requirement has a default that adds nothing.
protocol VideoSiteSupport {
    /// Whether this site's videos may be saved from `url`, although `VideoPolicy` refuses its host.
    func allows(_ url: URL) -> Bool
    /// The same for a yt-dlp argument that names such an address without being a URL.
    func allowsArgument(_ argument: String) -> Bool
    /// A watch-page address that identifies one video before the page's player exists.
    func isWatchPage(_ url: URL) -> Bool
    /// Whether yt-dlp's own extractor for this site beats reading the page's playing manifest.
    func hasDedicatedExtractor(_ url: URL) -> Bool
    /// Arguments added to every yt-dlp call (`helpers`: the app's VideoTools folder).
    func extractorArguments(helpers: URL) -> [String]
    /// Arguments for a quicker first yt-dlp probe of `url`; empty: none.
    func fastProbeArguments(for url: URL) -> [String]
    /// Elements holding a video's title on this site's pages (`hostPattern`: a JavaScript regular expression).
    var titleSelectors: (hostPattern: String, selectors: [String])? { get }
}

extension VideoSiteSupport {
    func allows(_ url: URL) -> Bool { false }
    func allowsArgument(_ argument: String) -> Bool { false }
    func isWatchPage(_ url: URL) -> Bool { false }
    func hasDedicatedExtractor(_ url: URL) -> Bool { false }
    func extractorArguments(helpers: URL) -> [String] { [] }
    func fastProbeArguments(for url: URL) -> [String] { [] }
    var titleSelectors: (hostPattern: String, selectors: [String])? { nil }
}
