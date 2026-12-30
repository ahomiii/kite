import CommonCrypto
import Foundation
import WebKit

/// Native Swift media parser & concurrent downloader for HLS (RFC 8216),
/// DASH (MPD), and direct progressive HTTP video/audio streams.
///
/// Key properties:
/// - Runs with macOS native TLS (identical to Safari/WKWebView), exact Kite UA,
///   true iframe Referer/Origin, and per-host scoped cookies from WKHTTPCookieStore.
/// - Enforces SSRF validation (`VideoSource.allowed`) on every manifest, variant,
///   key, segment, and HTTP redirect.
/// - Strictly refuses DRM-protected streams (FairPlay `skd://`, `SAMPLE-AES`,
///   Widevine, PlayReady, CENC/CBCS `<ContentProtection>`).
/// - Falls back to in-frame `fetch()` for session/CORS-bound non-DRM streams
///   when direct URLSession receives 401/403.
final class VideoNativeContext: @unchecked Sendable {
    let pageURL: URL
    let frameURL: URL
    let userAgent: String
    let extraHeaders: [String: String]
    /// Where `extraHeaders` (Authorization, custom tokens) were captured: they are sent
    /// only to this exact origin (scheme, host, port).
    let capturedOrigin: String?
    let cookies: [HTTPCookie]
    weak var webView: WKWebView?
    let frameInfo: WKFrameInfo?
    /// Keeps a hidden player's web view (VideoEmbedProbe) alive for frame fetches during a download.
    var keepAlive: AnyObject?

    init(pageURL: URL, frameURL: URL? = nil, userAgent: String, extraHeaders: [String: String] = [:],
         capturedFrom: URL? = nil, cookies: [HTTPCookie] = [], webView: WKWebView? = nil, frameInfo: WKFrameInfo? = nil) {
        self.pageURL = pageURL
        self.frameURL = frameURL ?? pageURL
        self.userAgent = userAgent
        self.extraHeaders = extraHeaders
        self.capturedOrigin = Self.origin(of: capturedFrom)
        self.cookies = cookies
        self.webView = webView
        self.frameInfo = frameInfo
    }

    var originHeader: String? {
        guard let c = URLComponents(url: frameURL, resolvingAgainstBaseURL: false),
              let scheme = c.scheme, let host = c.host else { return nil }
        if let port = c.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    /// "scheme://host:port" with the default port filled in.
    static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    /// The captured headers, for a request to their own origin only.
    func extraHeaders(for url: URL) -> [String: String] {
        capturedOrigin != nil && capturedOrigin == Self.origin(of: url) ? extraHeaders : [:]
    }

    /// Headers the engine sets itself: never taken from the captured ones.
    static let reservedHeaders: Set<String> = ["cookie", "host", "range", "referer", "origin", "user-agent"]

    func cookieHeader(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        // SameSite=Lax/Strict cookies stay off requests to another site than the page's,
        // as in the browser (these requests are subresource loads of the page).
        let crossSite = SiteOrigin.registrable(host) != SiteOrigin.registrable(pageURL.host ?? "")
        let isHTTPS = url.scheme?.lowercased() == "https"
        let reqPath = url.path.isEmpty ? "/" : url.path
        let now = Date()
        var pairs: [String] = []
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            let domainMatch: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                domainMatch = host == bare || host.hasSuffix(domain)
            } else {
                domainMatch = host == domain
            }
            guard domainMatch else { continue }
            if cookie.isSecure && !isHTTPS { continue }
            if crossSite, let policy = cookie.sameSitePolicy, policy == .sameSiteLax || policy == .sameSiteStrict { continue }
            if let exp = cookie.expiresDate, exp <= now { continue }
            let cPath = cookie.path.isEmpty ? "/" : cookie.path
            if cPath != "/" && !(reqPath == cPath || reqPath.hasPrefix(cPath.hasSuffix("/") ? cPath : cPath + "/")) {
                continue
            }
            pairs.append("\(cookie.name)=\(cookie.value)")
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }
}

/// Downloadable native media plan attached to a `VideoAsset.Variant`.
enum NativeMediaPlan: @unchecked Sendable {
    case hls(HLSPlan)
    case dash(DASHPlan)
    case direct(DirectPlan)

    struct HLSPlan: @unchecked Sendable {
        struct Variant: Sendable {
            let id: String
            let url: URL
            let bandwidth: Int?
            let width: Int?
            let height: Int?
            let fps: Double?
            let videoCodec: String
            let audioCodec: String
            let audioGroupID: String?
            let inlinePlaylist: String?
        }

        struct AudioRendition: Sendable {
            let id: String
            let groupID: String
            let name: String
            let language: String?
            let priority: Int        // 2 = DEFAULT=YES, 1 = AUTOSELECT=YES, 0 = other
            let url: URL
        }

        let variants: [Variant]
        let audioRenditions: [AudioRendition]
        let duration: Double?
        let context: VideoNativeContext
    }

    struct DASHPlan: @unchecked Sendable {
        struct SegmentItem: Sendable {
            let url: URL
            let byteRange: String?
        }

        struct Representation: Sendable {
            let id: String
            let isVideo: Bool
            let isAudio: Bool
            let width: Int?
            let height: Int?
            let bandwidth: Int?
            let fps: Double?
            let codec: String
            let ext: String
            let language: String?
            let initSegment: SegmentItem?
            let mediaSegments: [SegmentItem]
        }

        let videoReps: [Representation]
        let audioReps: [Representation]
        let duration: Double?
        let context: VideoNativeContext
    }

    struct DirectPlan: @unchecked Sendable {
        struct Stream: Sendable {
            let id: String
            let url: URL
            let height: Int?
            let contentLength: Int64?
            let contentType: String?
            let ext: String
        }

        let streams: [Stream]
        let context: VideoNativeContext
    }
}

// MARK: - HTTP Client with SSRF Redirect Guard + In-Frame Fallback

private class SSRFRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let context: VideoNativeContext
    var pageURL: URL { context.pageURL }
    init(context: VideoNativeContext) { self.context = context }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, VideoSource.allowed(target, from: pageURL) else {
            completionHandler(nil)
            return
        }
        // Another origin: the captured headers (Authorization, tokens) stay behind and
        // the cookies are chosen again for the new address.
        guard VideoNativeContext.origin(of: target) != VideoNativeContext.origin(of: task.currentRequest?.url) else {
            completionHandler(request)
            return
        }
        var next = request
        let standard: Set<String> = ["user-agent", "referer", "origin", "accept", "accept-encoding", "accept-language", "range"]
        for name in (next.allHTTPHeaderFields ?? [:]).keys where !standard.contains(name.lowercased()) {
            next.setValue(nil, forHTTPHeaderField: name)
        }
        for (name, value) in context.extraHeaders(for: target) where !VideoNativeContext.reservedHeaders.contains(name.lowercased()) {
            next.setValue(value, forHTTPHeaderField: name)
        }
        if let cookie = context.cookieHeader(for: target) { next.setValue(cookie, forHTTPHeaderField: "Cookie") }
        completionHandler(next)
    }
}

/// URLSession writes the response to disk and reports chunks on its serial delegate queue.
private final class DirectProgressDelegate: SSRFRedirectDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    let report: @Sendable (Int64, Int64) -> Void
    let expectedLength: Int64
    private var lastReport: TimeInterval = 0

    init(context: VideoNativeContext, expectedLength: Int64?, report: @escaping @Sendable (Int64, Int64) -> Void) {
        self.report = report
        self.expectedLength = expectedLength ?? 0
        super.init(context: context)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastReport >= 0.1 else { return }
        lastReport = now
        report(totalBytesWritten, max(expectedLength, totalBytesExpectedToWrite, totalBytesWritten))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// In-memory reads (`VideoNativeHTTP.fetchData`) that stop at their size limit as the bytes
/// arrive. `URLSession.data(for:)` buffers the whole body before anyone can look at its size,
/// and these reads run while a page merely plays (prewarm): a hostile server streaming an
/// endless "playlist" would otherwise fill Kite's own memory for the whole resource timeout.
private final class BoundedFetchDelegate: SSRFRedirectDelegate, URLSessionDataDelegate, @unchecked Sendable {
    /// One read. Its fields change on the session's serial delegate queue; `lock` guards the
    /// hand-over between that queue and the awaiting task (either may come first).
    final class Fetch: @unchecked Sendable {
        let limit: Int
        var data = Data()
        var response: URLResponse?
        var oversized = false
        /// A non-2xx answer: only its status matters, the body is not read.
        var statusOnly = false
        private let lock = NSLock()
        private var result: Result<(Data, URLResponse), Error>?
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

        init(limit: Int) { self.limit = limit }

        func attach(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ result: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }

    private let lock = NSLock()
    private var fetches: [Int: Fetch] = [:]

    func register(_ task: URLSessionTask, _ fetch: Fetch) {
        lock.lock(); fetches[task.taskIdentifier] = fetch; lock.unlock()
    }

    private func entry(for task: URLSessionTask, remove: Bool = false) -> Fetch? {
        lock.lock(); defer { lock.unlock() }
        return remove ? fetches.removeValue(forKey: task.taskIdentifier) : fetches[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let fetch = entry(for: dataTask) else { completionHandler(.allow); return }
        fetch.response = response
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            fetch.statusOnly = true
            completionHandler(.cancel)
        } else if response.expectedContentLength > Int64(fetch.limit) {
            fetch.oversized = true
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let fetch = entry(for: dataTask), !fetch.oversized else { return }
        if fetch.data.count + data.count > fetch.limit {
            fetch.oversized = true
            fetch.data = Data()
            dataTask.cancel()
            return
        }
        fetch.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let fetch = entry(for: task, remove: true) else { return }
        if fetch.oversized {
            fetch.finish(.failure(VideoError("The media response exceeded the allowed size.")))
        } else if fetch.statusOnly, let response = fetch.response {
            fetch.finish(.success((Data(), response)))
        } else if let error {
            fetch.finish(.failure(error))
        } else if let response = fetch.response ?? task.response {
            fetch.finish(.success((fetch.data, response)))
        } else {
            fetch.finish(.failure(VideoError("Invalid HTTP response.")))
        }
    }
}

final class VideoNativeHTTP: @unchecked Sendable {
    let context: VideoNativeContext
    private let session: URLSession
    private let delegate: SSRFRedirectDelegate
    /// `fetchData`'s own session (size-limited reads; see BoundedFetchDelegate).
    private let boundedSession: URLSession
    private let boundedDelegate: BoundedFetchDelegate
    private let lock = NSLock()
    private var preferFrameFetch = false

    init(context: VideoNativeContext) {
        self.context = context
        self.delegate = SSRFRedirectDelegate(context: context)
        // A stream found by a hidden player (VideoEmbedProbe): its CDN issued the links to
        // that player's browser session, so requests stay in the player's frame.
        preferFrameFetch = context.keepAlive != nil
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 8
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.boundedDelegate = BoundedFetchDelegate(context: context)
        self.boundedSession = URLSession(configuration: config, delegate: boundedDelegate, delegateQueue: nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
        boundedSession.invalidateAndCancel()
    }

    /// GET into memory, refusing (and cancelling) a body over `limit` bytes as it arrives.
    /// A non-2xx answer returns its response with an empty body.
    private func boundedData(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let task = boundedSession.dataTask(with: request)
        let fetch = BoundedFetchDelegate.Fetch(limit: limit)
        boundedDelegate.register(task, fetch)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fetch.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func makeRequest(url: URL, method: String = "GET", range: String? = nil) throws -> URLRequest {
        guard VideoSource.allowed(url, from: context.pageURL) else {
            throw VideoError("This media address is not permitted from this page.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(context.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(context.frameURL.absoluteString, forHTTPHeaderField: "Referer")
        if let origin = context.originHeader {
            req.setValue(origin, forHTTPHeaderField: "Origin")
        }
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        if let cookie = context.cookieHeader(for: url) {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        // Captured custom headers go back only to the exact origin they were captured from.
        for (k, v) in context.extraHeaders(for: url) where !VideoNativeContext.reservedHeaders.contains(k.lowercased()) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private var shouldUseFrameFetch: Bool {
        lock.lock(); defer { lock.unlock() }
        return preferFrameFetch
    }

    private func markPreferFrameFetch() {
        lock.lock(); preferFrameFetch = true; lock.unlock()
    }

    private func fetchViaFrame(url: URL, range: String? = nil, maxBytes: Int = VideoSniffer.frameFetchLimit) async throws -> Data {
        guard let web = context.webView else { throw VideoError("Browser frame is no longer available.") }
        let page = context.pageURL
        let frame = context.frameInfo
        let headers = context.extraHeaders(for: url)
        return try await VideoSniffer.fetchBytes(in: web, frame: frame, page: page, url: url, headers: headers, range: range, maxBytes: maxBytes)
    }

    /// Fetch data into memory (for manifests, keys, and media segments) with retries and frame fallback.
    func fetchData(url: URL, range: String? = nil, maxBytes: Int = 64 * 1024 * 1024) async throws -> (data: Data, finalURL: URL, contentType: String?) {
        try Task.checkCancellation()
        guard VideoSource.allowed(url, from: context.pageURL) else {
            throw VideoError("This media address is not permitted from this page.")
        }

        if shouldUseFrameFetch, context.webView != nil {
            if let data = try? await fetchViaFrame(url: url, range: range, maxBytes: maxBytes), data.count <= maxBytes {
                return (data, url, nil)
            }
        }

        var lastError: Error?
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 {
                try await Task.sleep(nanoseconds: UInt64(350_000_000 * attempt))
            }
            let req = try makeRequest(url: url, method: "GET", range: range)
            do {
                let (data, response) = try await boundedData(for: req, limit: maxBytes)
                guard let http = response as? HTTPURLResponse else {
                    throw VideoError("Invalid HTTP response.")
                }
                let finalURL = http.url ?? url
                guard VideoSource.allowed(finalURL, from: context.pageURL) else {
                    throw VideoError("This media address redirected to a disallowed destination.")
                }
                if (200...299).contains(http.statusCode) {
                    guard data.count <= maxBytes else {
                        throw VideoError("The media response exceeded the allowed size.")
                    }
                    let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
                    return (data, finalURL, ct)
                }
                if (http.statusCode == 401 || http.statusCode == 403), context.webView != nil {
                    if let frameData = try? await fetchViaFrame(url: url, range: range, maxBytes: maxBytes), frameData.count <= maxBytes {
                        markPreferFrameFetch()
                        return (frameData, url, nil)
                    }
                    throw VideoError("The site declined the download (HTTP \(http.statusCode)).")
                }
                if http.statusCode == 429 || http.statusCode >= 500 {
                    lastError = VideoError("Server temporarily returned HTTP \(http.statusCode).")
                    continue
                }
                throw VideoError("Server returned HTTP \(http.statusCode).")
            } catch {
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        if context.webView != nil, let frameData = try? await fetchViaFrame(url: url, range: range, maxBytes: maxBytes), frameData.count <= maxBytes {
            markPreferFrameFetch()
            return (frameData, url, nil)
        }
        throw lastError ?? VideoError("Failed to download media data.")
    }

    /// Lightweight metadata probe for a direct progressive URL.
    func probeDirect(url: URL) async throws -> (finalURL: URL, contentType: String?, contentLength: Int64?, acceptsRanges: Bool) {
        try Task.checkCancellation()
        let req = try makeRequest(url: url, method: "HEAD")
        if let (_, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode), let finalURL = http.url, VideoSource.allowed(finalURL, from: context.pageURL) {
            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
            let len = http.expectedContentLength > 0 ? http.expectedContentLength : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            let ranges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
            return (finalURL, ct, len, ranges)
        }
        // Fallback: single-byte Range GET using streaming bytes(for:) so we only
        // read HTTP response headers and never buffer a large body into memory.
        let rangeReq = try makeRequest(url: url, method: "GET", range: "bytes=0-0")
        let (stream, resp) = try await session.bytes(for: rangeReq)
        stream.task.cancel()
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let finalURL = http.url, VideoSource.allowed(finalURL, from: context.pageURL) else {
            throw VideoError("Could not inspect direct media URL.")
        }
        let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
        var totalLen: Int64?
        if let cr = http.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
            totalLen = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces))
        }
        if totalLen == nil {
            totalLen = http.expectedContentLength > 0 ? http.expectedContentLength : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        }
        return (finalURL, ct, totalLen, http.statusCode == 206)
    }

    /// Stream a direct progressive media file to disk with real-time progress reporting.
    func streamToFile(url: URL, destination: URL, expectedLength: Int64?,
                      progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        try Task.checkCancellation()
        let req = try makeRequest(url: url, method: "GET")
        let delegate = DirectProgressDelegate(context: context, expectedLength: expectedLength, report: progress)
        let temporary: URL
        do {
            let (file, response) = try await session.download(for: req, delegate: delegate)
            guard let http = response as? HTTPURLResponse, VideoSource.allowed(http.url, from: context.pageURL),
                  (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: file)
                throw VideoError("The server declined the media download.")
            }
            temporary = file
        } catch {
            try Task.checkCancellation()
            guard context.webView != nil else { throw error }
            let data = try await fetchViaFrame(url: url)
            guard !data.isEmpty else { throw error }
            try data.write(to: destination)
            progress(Int64(data.count), Int64(data.count))
            return
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        let received = Int64(try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard received > 0 else { throw VideoError("The server returned an empty file.") }
        try FileManager.default.moveItem(at: temporary, to: destination)
        progress(received, received)
    }
}

// MARK: - Native Inspection (HLS / DASH / Direct)

enum VideoNativeEngine {

    /// Inspect an HLS manifest (either already captured inline or fetched over HTTP).
    static func inspectHLS(url: URL, inlineManifest: String? = nil, title: String,
                           context: VideoNativeContext) async throws -> VideoAsset {
        let http = VideoNativeHTTP(context: context)
        defer { http.invalidate() }

        let manifestText: String
        let baseURL: URL
        if let inline = inlineManifest, !inline.isEmpty {
            manifestText = inline
            baseURL = url
        } else {
            let (data, finalURL, _) = try await http.fetchData(url: url, maxBytes: 4 * 1024 * 1024)
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw VideoError("Could not read HLS playlist.")
            }
            manifestText = text
            baseURL = finalURL
        }

        let cleaned = manifestText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.hasPrefix("#EXTM3U") else {
            throw VideoError("The address did not return a valid HLS playlist.")
        }
        try checkHLSDRM(cleaned)

        let lines = cleaned.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if lines.contains("#EXT-X-I-FRAMES-ONLY") || lines.contains("#EXT-X-IMAGES-ONLY") {
            throw VideoError("This playlist only contains preview thumbnails, not video.")
        }
        let isMaster = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") }

        var variants: [NativeMediaPlan.HLSPlan.Variant] = []
        var audioRenditions: [NativeMediaPlan.HLSPlan.AudioRendition] = []
        var duration: Double?

        if isMaster {
            var audioIdx = 0
            for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseHLSAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                guard attrs["TYPE"]?.uppercased() == "AUDIO",
                      let groupID = attrs["GROUP-ID"],
                      let rawURI = attrs["URI"],
                      let audioURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL,
                      VideoSource.allowed(audioURL, from: context.pageURL) else { continue }
                audioIdx += 1
                let prio = attrs["DEFAULT"]?.uppercased() == "YES" ? 2 : (attrs["AUTOSELECT"]?.uppercased() == "YES" ? 1 : 0)
                audioRenditions.append(.init(
                    id: "hls-audio-\(audioIdx)",
                    groupID: groupID,
                    name: attrs["NAME"] ?? "Audio \(audioIdx)",
                    language: attrs["LANGUAGE"],
                    priority: prio,
                    url: audioURL
                ))
            }

            var variantIdx = 0
            var i = 0
            while i < lines.count {
                let line = lines[i]
                if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    let attrs = parseHLSAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                    var j = i + 1
                    while j < lines.count && (lines[j].isEmpty || lines[j].hasPrefix("#")) { j += 1 }
                    if j < lines.count, let varURL = URL(string: lines[j], relativeTo: baseURL)?.absoluteURL,
                       VideoSource.allowed(varURL, from: context.pageURL) {
                        let (w, h) = parseResolution(attrs["RESOLUTION"])
                        let bw = (attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"]).flatMap(Int.init)
                        let fps = attrs["FRAME-RATE"].flatMap(Double.init)
                        let (vCodec, aCodec) = parseHLSCodecs(attrs["CODECS"])
                        let audioGroup = attrs["AUDIO"]
                        let hasSeparateAudio = audioGroup.map { g in audioRenditions.contains { $0.groupID == g } } ?? false
                        variantIdx += 1
                        variants.append(.init(
                            id: "hls-v\(variantIdx)",
                            url: varURL,
                            bandwidth: bw,
                            width: w,
                            height: h,
                            fps: fps,
                            videoCodec: vCodec.isEmpty ? "h264" : vCodec,
                            audioCodec: hasSeparateAudio ? "" : (aCodec.isEmpty ? "aac" : aCodec),
                            audioGroupID: hasSeparateAudio ? audioGroup : nil,
                            inlinePlaylist: nil
                        ))
                    }
                    i = j + 1
                } else {
                    i += 1
                }
            }

            guard !variants.isEmpty else {
                throw VideoError("No downloadable variants were found in this HLS playlist.")
            }

            // Probe one variant (prefer lowest-bandwidth for speed) to read duration, live status, and DRM keys.
            let sampleVariant = variants.min { ($0.bandwidth ?? Int.max) < ($1.bandwidth ?? Int.max) } ?? variants[0]
            if let (sampleData, _, _) = try? await http.fetchData(url: sampleVariant.url, maxBytes: 4 * 1024 * 1024),
               let sampleText = String(data: sampleData, encoding: .utf8) ?? String(data: sampleData, encoding: .isoLatin1) {
                try checkHLSDRM(sampleText)
                let parsed = try parseHLSMediaPlaylist(sampleText, baseURL: sampleVariant.url, pageURL: context.pageURL)
                duration = parsed.duration
            }
        } else {
            let parsed = try parseHLSMediaPlaylist(cleaned, baseURL: baseURL, pageURL: context.pageURL)
            duration = parsed.duration
            variants.append(.init(
                id: "hls-media-1",
                url: baseURL,
                bandwidth: nil,
                width: nil,
                height: nil,
                fps: nil,
                videoCodec: "h264",
                audioCodec: "aac",
                audioGroupID: nil,
                inlinePlaylist: cleaned
            ))
        }

        let plan = NativeMediaPlan.HLSPlan(variants: variants, audioRenditions: audioRenditions, duration: duration, context: context)
        var streamFormats: [VideoAsset.StreamFormat] = []
        for v in variants {
            let hasAudio = v.audioGroupID == nil
            let kbps = v.bandwidth.map { Double($0) / 1000.0 }
            streamFormats.append(VideoAsset.StreamFormat(
                formatID: v.id,
                ext: "mp4",
                vcodec: v.videoCodec,
                acodec: hasAudio ? (v.audioCodec.isEmpty ? "aac" : v.audioCodec) : "",
                hasVideo: true,
                hasAudio: hasAudio,
                height: v.height,
                abr: nil,
                vbr: kbps,
                tbr: kbps,
                filesize: nil,
                filesizeApprox: nil,
                fps: v.fps
            ))
        }
        for a in audioRenditions {
            streamFormats.append(VideoAsset.StreamFormat(
                formatID: a.id,
                ext: "m4a",
                vcodec: "",
                acodec: "aac",
                hasVideo: false,
                hasAudio: true,
                height: nil,
                abr: 128,
                vbr: nil,
                tbr: 128,
                filesize: nil,
                filesizeApprox: nil,
                fps: nil
            ))
        }

        let heights = Array(Set(variants.compactMap(\.height))).sorted(by: >)
        let hasAudio = !audioRenditions.isEmpty || variants.contains { $0.audioGroupID == nil }
        let assetVariant = VideoAsset.Variant(
            blob: nil,
            nativePlan: .hls(plan),
            metadata: Data(),
            height: heights.first,
            heights: heights,
            audioRates: audioRenditions.isEmpty ? [] : [128],
            hasVideo: true,
            hasAudio: hasAudio,
            duration: duration,
            formats: streamFormats
        )
        return VideoAsset(title: title.isEmpty ? "Video" : title, variants: [assetVariant])
    }

    /// Inspect a DASH MPD manifest natively in Swift.
    static func inspectDASH(url: URL, inlineManifest: String? = nil, title: String,
                            context: VideoNativeContext) async throws -> VideoAsset {
        let http = VideoNativeHTTP(context: context)
        defer { http.invalidate() }

        let xmlData: Data
        let baseURL: URL
        if let inline = inlineManifest, !inline.isEmpty {
            xmlData = Data(inline.utf8)
            baseURL = url
        } else {
            let (data, finalURL, _) = try await http.fetchData(url: url, maxBytes: 4 * 1024 * 1024)
            xmlData = data
            baseURL = finalURL
        }

        let parsed = try DASHManifestParser.parse(data: xmlData, manifestURL: baseURL, pageURL: context.pageURL)
        let plan = NativeMediaPlan.DASHPlan(
            videoReps: parsed.videoReps,
            audioReps: parsed.audioReps,
            duration: parsed.duration,
            context: context
        )

        var formats: [VideoAsset.StreamFormat] = []
        for rep in parsed.videoReps {
            let kbps = rep.bandwidth.map { Double($0) / 1000.0 }
            formats.append(VideoAsset.StreamFormat(
                formatID: rep.id,
                ext: rep.ext,
                vcodec: VideoFormat.canonicalCodec(rep.codec),
                acodec: rep.isAudio ? "aac" : "",
                hasVideo: true,
                hasAudio: rep.isAudio,
                height: rep.height,
                abr: nil,
                vbr: kbps,
                tbr: kbps,
                filesize: nil,
                filesizeApprox: nil,
                fps: rep.fps
            ))
        }
        for rep in parsed.audioReps {
            let kbps = rep.bandwidth.map { Double($0) / 1000.0 }
            formats.append(VideoAsset.StreamFormat(
                formatID: rep.id,
                ext: rep.ext,
                vcodec: "",
                acodec: VideoFormat.canonicalCodec(rep.codec),
                hasVideo: false,
                hasAudio: true,
                height: nil,
                abr: kbps,
                vbr: nil,
                tbr: kbps,
                filesize: nil,
                filesizeApprox: nil,
                fps: nil
            ))
        }
        guard !formats.isEmpty else {
            throw VideoError("No downloadable streams were found in this DASH manifest.")
        }

        let heights = Array(Set(parsed.videoReps.compactMap(\.height))).sorted(by: >)
        let audioRates = Array(Set(parsed.audioReps.compactMap { $0.bandwidth.map { max(1, Int((Double($0) / 1000.0).rounded())) } })).sorted(by: >)
        let hasVideo = !parsed.videoReps.isEmpty
        let hasAudio = !parsed.audioReps.isEmpty || parsed.videoReps.contains(where: \.isAudio)

        let assetVariant = VideoAsset.Variant(
            blob: nil,
            nativePlan: .dash(plan),
            metadata: Data(),
            height: heights.first,
            heights: heights,
            audioRates: audioRates,
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            duration: parsed.duration,
            formats: formats
        )
        return VideoAsset(title: title.isEmpty ? "Video" : title, variants: [assetVariant])
    }

    /// Inspect one or more direct progressive HTTP media URLs (e.g. MP4/WebM/MKV).
    static func inspectDirect(locations: [VideoSource.Location], title: String,
                              context: VideoNativeContext, loadedAudio: Bool? = nil) async throws -> VideoAsset {
        let http = VideoNativeHTTP(context: context)
        defer { http.invalidate() }

        var streams: [NativeMediaPlan.DirectPlan.Stream] = []
        var formats: [VideoAsset.StreamFormat] = []

        for (index, loc) in locations.enumerated() {
            guard VideoSource.allowed(loc.url, from: context.pageURL) else { continue }
            guard let info = try? await http.probeDirect(url: loc.url) else { continue }
            let ct = info.contentType ?? ""
            // Reject HTML or non-media documents masquerading as video links.
            if ct.hasPrefix("text/") || ct.contains("html") || ct.contains("json") || ct.contains("javascript") {
                continue
            }
            if ct.contains("mpegurl") {
                return try await inspectHLS(url: info.finalURL, title: title, context: context)
            }
            if ct.contains("dash+xml") {
                return try await inspectDASH(url: info.finalURL, title: title, context: context)
            }
            let ext = guessExt(url: info.finalURL, contentType: ct)
            let id = "direct-\(index + 1)"
            streams.append(.init(id: id, url: info.finalURL, height: loc.height, contentLength: info.contentLength, contentType: ct, ext: ext))
            let vcodec = ext == "webm" ? "vp9" : "h264"
            let acodec = ext == "webm" ? "opus" : "aac"
            formats.append(VideoAsset.StreamFormat(
                formatID: id,
                ext: ext,
                vcodec: vcodec,
                acodec: loadedAudio == false ? "" : acodec,
                hasVideo: !ct.hasPrefix("audio/"),
                hasAudio: loadedAudio ?? true,
                height: loc.height,
                abr: nil,
                vbr: nil,
                tbr: nil,
                filesize: info.contentLength,
                filesizeApprox: nil,
                fps: nil
            ))
        }

        guard !streams.isEmpty else {
            throw VideoError("No downloadable media stream was found at this address.")
        }

        let heights = Array(Set(streams.compactMap(\.height))).sorted(by: >)
        let plan = NativeMediaPlan.DirectPlan(streams: streams, context: context)
        let assetVariant = VideoAsset.Variant(
            blob: nil,
            nativePlan: .direct(plan),
            metadata: Data(),
            height: heights.first,
            heights: heights,
            audioRates: [],
            hasVideo: formats.contains(where: \.hasVideo),
            hasAudio: formats.contains(where: \.hasAudio),
            duration: nil,
            formats: formats
        )
        return VideoAsset(title: title.isEmpty ? "Video" : title, variants: [assetVariant])
    }

    // MARK: - Download Execution

    /// Downloads the chosen tracks from a `NativeMediaPlan` into `directory`,
    /// returning one file (muxed or single track) or two files (separate video & audio)
    /// ready for `VideoTransfer`'s final ffmpeg verification/remux stage.
    static func download(plan: NativeMediaPlan, tracks: VideoTracks, quality: Int?, format: VideoFormat,
                         directory: URL, progress: @escaping @MainActor (VideoTransfer.ProgressUpdate) -> Void) async throws -> [URL] {
        switch plan {
        case .hls(let hls):
            return try await downloadHLS(hls, tracks: tracks, quality: quality, format: format, directory: directory, progress: progress)
        case .dash(let dash):
            return try await downloadDASH(dash, tracks: tracks, quality: quality, format: format, directory: directory, progress: progress)
        case .direct(let direct):
            return try await downloadDirect(direct, quality: quality, directory: directory, progress: progress)
        }
    }

    private static func downloadDirect(_ plan: NativeMediaPlan.DirectPlan, quality: Int?,
                                       directory: URL, progress: @escaping @MainActor (VideoTransfer.ProgressUpdate) -> Void) async throws -> [URL] {
        let chosen: NativeMediaPlan.DirectPlan.Stream
        if let quality, let exact = plan.streams.first(where: { $0.height == quality }) {
            chosen = exact
        } else {
            chosen = plan.streams.max { ($0.height ?? 0) < ($1.height ?? 0) } ?? plan.streams[0]
        }
        let http = VideoNativeHTTP(context: plan.context)
        defer { http.invalidate() }
        let out = directory.appendingPathComponent("source.\(chosen.ext)")
        try await http.streamToFile(url: chosen.url, destination: out, expectedLength: chosen.contentLength) { done, total in
            Task { @MainActor in progress(.downloading(completed: done, total: total)) }
        }
        return [out]
    }

    private static func downloadHLS(_ plan: NativeMediaPlan.HLSPlan, tracks: VideoTracks, quality: Int?, format: VideoFormat,
                                    directory: URL, progress: @escaping @MainActor (VideoTransfer.ProgressUpdate) -> Void) async throws -> [URL] {
        let http = VideoNativeHTTP(context: plan.context)
        defer { http.invalidate() }

        // Select video variant matching requested quality (or highest available).
        let matchingVideo = quality.map { q in plan.variants.filter { $0.height == q } } ?? []
        let videoPool = matchingVideo.isEmpty ? plan.variants : matchingVideo
        let preferredVideo = videoPool.filter { format.videoCodecCompatible($0.videoCodec) }
        let videoCandidates = preferredVideo.isEmpty ? videoPool : preferredVideo
        let selectedVideo = videoCandidates.max { a, b in
            let ah = a.height ?? 0, bh = b.height ?? 0
            if ah != bh { return ah < bh }
            return (a.bandwidth ?? 0) < (b.bandwidth ?? 0)
        } ?? plan.variants[0]

        // Select matching audio rendition if this variant has a separate AUDIO group.
        let selectedAudio: NativeMediaPlan.HLSPlan.AudioRendition? = {
            if let group = selectedVideo.audioGroupID {
                let matching = plan.audioRenditions.filter { $0.groupID == group }
                return matching.max { $0.priority < $1.priority }
            }
            if tracks == .audio, !plan.audioRenditions.isEmpty {
                return plan.audioRenditions.max { $0.priority < $1.priority }
            }
            return nil
        }()

        let needVideo = tracks != .audio || selectedAudio == nil
        let needAudio = tracks != .video && selectedAudio != nil

        let progressTracker = ConcurrentProgressTracker { done, total in
            Task { @MainActor in progress(.downloading(completed: done, total: total)) }
        }

        var outputs: [URL] = []
        if needVideo {
            let videoOut = directory.appendingPathComponent("source_video.media")
            let playlistText: String
            let baseURL: URL
            if let inline = selectedVideo.inlinePlaylist {
                playlistText = inline
                baseURL = selectedVideo.url
            } else {
                let (data, finalURL, _) = try await http.fetchData(url: selectedVideo.url, maxBytes: 4 * 1024 * 1024)
                guard let txt = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    throw VideoError("Could not read HLS video playlist.")
                }
                playlistText = txt
                baseURL = finalURL
            }
            try checkHLSDRM(playlistText)
            let media = try parseHLSMediaPlaylist(playlistText, baseURL: baseURL, pageURL: plan.context.pageURL)
            let estBytes = media.duration.flatMap { d in selectedVideo.bandwidth.map { VideoFormat.estimateBytes(Double($0) / 8.0 * d) } } ?? 0
            progressTracker.addEstimatedTotal(estBytes)
            try await fetchHLSMediaPlaylist(media, http: http, destination: videoOut, tracker: progressTracker)
            outputs.append(videoOut)
        }

        if needAudio, let audio = selectedAudio {
            let audioOut = directory.appendingPathComponent("source_audio.media")
            let (data, finalURL, _) = try await http.fetchData(url: audio.url, maxBytes: 4 * 1024 * 1024)
            guard let txt = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw VideoError("Could not read HLS audio playlist.")
            }
            try checkHLSDRM(txt)
            let media = try parseHLSMediaPlaylist(txt, baseURL: finalURL, pageURL: plan.context.pageURL)
            try await fetchHLSMediaPlaylist(media, http: http, destination: audioOut, tracker: progressTracker)
            outputs.append(audioOut)
        }

        guard !outputs.isEmpty else { throw VideoError("No media tracks were selected for download.") }
        return outputs
    }

    private static func downloadDASH(_ plan: NativeMediaPlan.DASHPlan, tracks: VideoTracks, quality: Int?, format: VideoFormat,
                                     directory: URL, progress: @escaping @MainActor (VideoTransfer.ProgressUpdate) -> Void) async throws -> [URL] {
        let http = VideoNativeHTTP(context: plan.context)
        defer { http.invalidate() }

        let selectedVideo: NativeMediaPlan.DASHPlan.Representation? = {
            guard tracks != .audio, !plan.videoReps.isEmpty else { return nil }
            let byHeight = quality.map { q in plan.videoReps.filter { $0.height == q } } ?? []
            let pool = byHeight.isEmpty ? plan.videoReps : byHeight
            let preferred = pool.filter { format.videoCodecCompatible($0.codec) }
            let candidates = preferred.isEmpty ? pool : preferred
            return candidates.max { ($0.height ?? 0, $0.bandwidth ?? 0) < ($1.height ?? 0, $1.bandwidth ?? 0) }
        }()

        let selectedAudio: NativeMediaPlan.DASHPlan.Representation? = {
            guard tracks != .video, !plan.audioReps.isEmpty else { return nil }
            let byRate: [NativeMediaPlan.DASHPlan.Representation]
            if tracks == .audio, let q = quality {
                byRate = plan.audioReps.filter { rep in
                    guard let bw = rep.bandwidth else { return false }
                    return Int((Double(bw) / 1000.0).rounded()) == q
                }
            } else { byRate = [] }
            let pool = byRate.isEmpty ? plan.audioReps : byRate
            let preferred = pool.filter { format.audioCodecCompatible($0.codec) }
            let candidates = preferred.isEmpty ? pool : preferred
            return candidates.max { ($0.bandwidth ?? 0) < ($1.bandwidth ?? 0) }
        }()

        let tracker = ConcurrentProgressTracker { done, total in
            Task { @MainActor in progress(.downloading(completed: done, total: total)) }
        }
        if let dur = plan.duration {
            let vBytes = selectedVideo?.bandwidth.map { VideoFormat.estimateBytes(Double($0) / 8.0 * dur) } ?? 0
            let aBytes = selectedAudio?.bandwidth.map { VideoFormat.estimateBytes(Double($0) / 8.0 * dur) } ?? 0
            tracker.addEstimatedTotal(VideoFormat.addBytes(vBytes, aBytes))
        }

        var outputs: [URL] = []
        if let vRep = selectedVideo {
            let out = directory.appendingPathComponent("source_video.\(vRep.ext)")
            try await fetchDASHRepresentation(vRep, http: http, destination: out, tracker: tracker)
            outputs.append(out)
        }
        if let aRep = selectedAudio {
            let out = directory.appendingPathComponent("source_audio.\(aRep.ext)")
            try await fetchDASHRepresentation(aRep, http: http, destination: out, tracker: tracker)
            outputs.append(out)
        }
        guard !outputs.isEmpty else { throw VideoError("This track or quality is unavailable.") }
        return outputs
    }

    // MARK: - HLS Playlist Parsing & Concurrent Segment Assembly

    private struct HLSSegment {
        let index: Int
        let url: URL
        let byteRange: String?
        let keyURL: URL?
        let iv: Data?
        let mediaSequence: UInt64
        let mapURL: URL?
        let mapRange: String?
    }

    private struct ParsedHLSMedia {
        let segments: [HLSSegment]
        let duration: Double?
        let isLive: Bool
    }

    static func checkHLSDRM(_ text: String) throws {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("#EXT-X-KEY:") || trimmed.hasPrefix("#EXT-X-SESSION-KEY:") else { continue }
            let upper = trimmed.uppercased()
            if upper.contains("METHOD=SAMPLE-AES") ||
               upper.contains("STREAMINGKEYDELIVERY") ||
               upper.contains("EDEF8BA9") ||
               upper.contains("PLAYREADY") ||
               upper.contains("WIDEVINE") ||
               upper.contains("FAIRPLAY") ||
               trimmed.lowercased().contains("skd://") {
                throw VideoError("This player uses copy protection. Its video cannot be saved.")
            }
        }
    }

    private static func parseHLSMediaPlaylist(_ text: String, baseURL: URL, pageURL: URL) throws -> ParsedHLSMedia {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var hasEndlist = false
        var isVOD = false
        var mediaSequence: UInt64 = 0
        var totalDuration: Double = 0
        var currentKeyURL: URL?
        var currentIV: Data?
        var currentMapURL: URL?
        var currentMapRange: String?
        var pendingByteRange: String?
        var lastByteRangeEnd: Int64 = 0
        var segments: [HLSSegment] = []

        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line == "#EXT-X-ENDLIST" {
                hasEndlist = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                if line.uppercased().contains("VOD") { isVOD = true }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = UInt64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseHLSAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"]?.uppercased() ?? "NONE"
                if method == "NONE" {
                    currentKeyURL = nil; currentIV = nil
                } else if method == "AES-128" {
                    guard let rawURI = attrs["URI"],
                          let keyURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL,
                          VideoSource.allowed(keyURL, from: pageURL) else {
                        throw VideoError("This stream uses a disallowed or invalid encryption key address.")
                    }
                    currentKeyURL = keyURL
                    currentIV = attrs["IV"].flatMap(parseHexIV)
                } else {
                    throw VideoError("This player uses copy protection. Its video cannot be saved.")
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseHLSAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let rawURI = attrs["URI"], let mapURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL {
                    guard VideoSource.allowed(mapURL, from: pageURL) else {
                        throw VideoError("This stream references a disallowed initialization segment.")
                    }
                    currentMapURL = mapURL
                    currentMapRange = attrs["BYTERANGE"].flatMap { parseHLSByteRange($0, lastEnd: &lastByteRangeEnd) }
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count)).trimmingCharacters(in: .whitespaces)
                pendingByteRange = parseHLSByteRange(raw, lastEnd: &lastByteRangeEnd)
            } else if line.hasPrefix("#EXTINF:") {
                let body = String(line.dropFirst("#EXTINF:".count))
                let durStr = body.split(separator: ",").first.map(String.init) ?? ""
                if let d = Double(durStr.trimmingCharacters(in: .whitespaces)), d.isFinite && d > 0 {
                    totalDuration += d
                }
            } else if !line.isEmpty && !line.hasPrefix("#") {
                guard let segURL = URL(string: line, relativeTo: baseURL)?.absoluteURL,
                      VideoSource.allowed(segURL, from: pageURL) else {
                    throw VideoError("This playlist references a disallowed segment address.")
                }
                // Wrapping: a hostile EXT-X-MEDIA-SEQUENCE near UInt64.max must not trap (it only feeds the IV).
                let seq = mediaSequence &+ UInt64(segments.count)
                segments.append(HLSSegment(
                    index: segments.count,
                    url: segURL,
                    byteRange: pendingByteRange,
                    keyURL: currentKeyURL,
                    iv: currentIV,
                    mediaSequence: seq,
                    mapURL: currentMapURL,
                    mapRange: currentMapRange
                ))
                pendingByteRange = nil
            }
            i += 1
        }

        let isLive = !hasEndlist && !isVOD && !segments.isEmpty
        if isLive {
            throw VideoError("This video is live. Try again when a recording is available.")
        }
        guard !segments.isEmpty else {
            throw VideoError("No media segments were found in this HLS playlist.")
        }
        let subtitleExts: Set<String> = ["vtt", "webvtt", "srt", "ttml", "dfxp", "scc"]
        if segments.prefix(8).allSatisfy({ subtitleExts.contains($0.url.pathExtension.lowercased()) }) {
            throw VideoError("This playlist contains subtitles rather than video.")
        }
        return ParsedHLSMedia(segments: segments, duration: totalDuration > 0 ? totalDuration : nil, isLive: isLive)
    }

    private static func fetchHLSMediaPlaylist(_ media: ParsedHLSMedia, http: VideoNativeHTTP,
                                              destination: URL, tracker: ConcurrentProgressTracker) async throws {
        // Pre-fetch unique AES-128 keys & init map segments once.
        var keys: [URL: Data] = [:]
        for seg in media.segments {
            if let kURL = seg.keyURL, keys[kURL] == nil {
                let (kData, _, _) = try await http.fetchData(url: kURL, maxBytes: 1024)
                guard kData.count == 16 else { throw VideoError("Invalid AES-128 key returned by stream.") }
                keys[kURL] = kData
            }
        }
        var initMaps: [String: Data] = [:]
        for seg in media.segments {
            if let mURL = seg.mapURL {
                let mapKey = mURL.absoluteString + "|" + (seg.mapRange ?? "")
                if initMaps[mapKey] == nil {
                    let (mData, _, _) = try await http.fetchData(url: mURL, range: seg.mapRange, maxBytes: 16 * 1024 * 1024)
                    initMaps[mapKey] = stripDisguisedTSPrefixIfNeeded(mData, hasInitMap: true)
                }
            }
        }

        let workDir = destination.deletingLastPathComponent().appendingPathComponent("segs-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let totalCount = media.segments.count
        let maxConcurrency = 6
        let keySnapshot = keys

        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIdx = 0
            func schedule(_ seg: HLSSegment) {
                group.addTask {
                    let (raw, _, _) = try await http.fetchData(url: seg.url, range: seg.byteRange, maxBytes: 64 * 1024 * 1024)
                    var payload = raw
                    if let kURL = seg.keyURL, let keyData = keySnapshot[kURL] {
                        let iv = seg.iv ?? sequenceIV(seg.mediaSequence)
                        payload = try decryptAES128CBC(payload, key: keyData, iv: iv)
                    }
                    payload = stripDisguisedTSPrefixIfNeeded(payload, hasInitMap: seg.mapURL != nil)
                    let segFile = workDir.appendingPathComponent(String(format: "%06d.seg", seg.index))
                    try payload.write(to: segFile)
                    tracker.addBytes(Int64(payload.count), completedSegments: 1, totalSegments: totalCount)
                }
            }

            while nextIdx < min(maxConcurrency, totalCount) {
                schedule(media.segments[nextIdx])
                nextIdx += 1
            }
            while try await group.next() != nil {
                if nextIdx < totalCount {
                    schedule(media.segments[nextIdx])
                    nextIdx += 1
                }
            }
        }

        // Assemble in exact sequence order (prepend init map whenever it changes).
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw VideoError("Could not create assembled media file.")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var writtenMapKey: String?
        for seg in media.segments {
            try Task.checkCancellation()
            let segFile = workDir.appendingPathComponent(String(format: "%06d.seg", seg.index))
            let data = try Data(contentsOf: segFile)
            if let mURL = seg.mapURL {
                let mapKey = mURL.absoluteString + "|" + (seg.mapRange ?? "")
                if writtenMapKey != mapKey, let mData = initMaps[mapKey] {
                    // A TS playlist can use the entire first segment as its initialization map.
                    if mData != data { try handle.write(contentsOf: mData) }
                    writtenMapKey = mapKey
                }
            }
            try handle.write(contentsOf: data)
            try? FileManager.default.removeItem(at: segFile)
        }
    }

    private static func fetchDASHRepresentation(_ rep: NativeMediaPlan.DASHPlan.Representation, http: VideoNativeHTTP,
                                                destination: URL, tracker: ConcurrentProgressTracker) async throws {
        // Single-file BaseURL representation (no separate init + segment list): stream directly!
        if rep.initSegment == nil, rep.mediaSegments.count == 1, rep.mediaSegments[0].byteRange == nil {
            try await http.streamToFile(url: rep.mediaSegments[0].url, destination: destination, expectedLength: nil) { done, total in
                tracker.setDirect(done: done, total: total)
            }
            return
        }

        let workDir = destination.deletingLastPathComponent().appendingPathComponent("dash-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        var initData: Data?
        if let initSeg = rep.initSegment {
            let (data, _, _) = try await http.fetchData(url: initSeg.url, range: initSeg.byteRange, maxBytes: 16 * 1024 * 1024)
            initData = data
        }

        let totalCount = rep.mediaSegments.count
        let maxConcurrency = 6
        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIdx = 0
            func schedule(_ idx: Int) {
                let seg = rep.mediaSegments[idx]
                group.addTask {
                    let (data, _, _) = try await http.fetchData(url: seg.url, range: seg.byteRange, maxBytes: 64 * 1024 * 1024)
                    let segFile = workDir.appendingPathComponent(String(format: "%06d.seg", idx))
                    try data.write(to: segFile)
                    tracker.addBytes(Int64(data.count), completedSegments: 1, totalSegments: totalCount)
                }
            }
            while nextIdx < min(maxConcurrency, totalCount) {
                schedule(nextIdx); nextIdx += 1
            }
            while try await group.next() != nil {
                if nextIdx < totalCount { schedule(nextIdx); nextIdx += 1 }
            }
        }

        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw VideoError("Could not create assembled DASH media file.")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        if let initData { try handle.write(contentsOf: initData) }
        for idx in 0..<totalCount {
            try Task.checkCancellation()
            let segFile = workDir.appendingPathComponent(String(format: "%06d.seg", idx))
            let data = try Data(contentsOf: segFile)
            try handle.write(contentsOf: data)
            try? FileManager.default.removeItem(at: segFile)
        }
    }

    // MARK: - Helpers (Attributes, AES-128, TS Sync, Extensions)

    private static func parseHLSAttributes(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var i = raw.startIndex
        while i < raw.endIndex {
            while i < raw.endIndex && (raw[i] == " " || raw[i] == ",") { i = raw.index(after: i) }
            guard let eq = raw[i...].firstIndex(of: "=") else { break }
            let key = String(raw[i..<eq]).trimmingCharacters(in: .whitespaces).uppercased()
            i = raw.index(after: eq)
            guard i < raw.endIndex else { break }
            let value: String
            if raw[i] == "\"" {
                i = raw.index(after: i)
                let start = i
                while i < raw.endIndex && raw[i] != "\"" { i = raw.index(after: i) }
                value = String(raw[start..<i])
                if i < raw.endIndex { i = raw.index(after: i) }
            } else {
                let start = i
                while i < raw.endIndex && raw[i] != "," { i = raw.index(after: i) }
                value = String(raw[start..<i]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty { result[key] = value }
        }
        return result
    }

    private static func parseResolution(_ raw: String?) -> (Int?, Int?) {
        guard let raw else { return (nil, nil) }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return (nil, nil) }
        return (w, h)
    }

    private static func parseHLSCodecs(_ raw: String?) -> (video: String, audio: String) {
        guard let raw else { return ("", "") }
        var video = "", audio = ""
        for token in raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            let c = VideoFormat.canonicalCodec(token)
            if ["h264", "hevc", "av1", "vp9", "vp8", "mpeg4"].contains(c) { video = c }
            else if ["aac", "mp3", "opus", "ac3", "eac3", "flac", "alac", "vorbis"].contains(c) { audio = c }
        }
        return (video, audio)
    }

    private static func parseHLSByteRange(_ raw: String, lastEnd: inout Int64) -> String? {
        // An empty value ("#EXT-X-BYTERANGE:") splits into no parts, and page-supplied numbers
        // near Int64.max overflow: both used to trap, crashing Kite from a playlist.
        let parts = raw.split(separator: "@")
        guard let first = parts.first, let length = Int64(first), length > 0 else { return nil }
        let start = parts.count > 1 ? (Int64(parts[1]) ?? lastEnd) : lastEnd
        guard start >= 0 else { return nil }
        let (end, overflow) = start.addingReportingOverflow(length - 1)
        guard !overflow, end < Int64.max else { return nil }
        lastEnd = end + 1
        return "bytes=\(start)-\(end)"
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        if hex.count < 32 { hex = String(repeating: "0", count: 32 - hex.count) + hex }
        guard hex.count == 32 else { return nil }
        var out = Data(capacity: 16)
        var i = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<next], radix: 16) else { return nil }
            out.append(b)
            i = next
        }
        return out
    }

    private static func sequenceIV(_ seq: UInt64) -> Data {
        var iv = Data(repeating: 0, count: 8)
        var big = seq.bigEndian
        withUnsafeBytes(of: &big) { iv.append(contentsOf: $0) }
        return iv
    }

    private static func decryptAES128CBC(_ ciphertext: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128, !ciphertext.isEmpty else {
            throw VideoError("Invalid AES-128 stream encryption parameters.")
        }
        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        let outCap = out.count
        var outLen: size_t = 0
        // Arrays for the key and IV: every nested `Data.withUnsafeBytes` multiplies the machine code by
        // Data's four storage forms (30 KB with four levels; see ImportCrypto.cbc).
        let key = [UInt8](key), iv = [UInt8](iv)
        let status = out.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { inBuf in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionPKCS7Padding),
                    key, key.count,
                    iv,
                    inBuf.baseAddress, ciphertext.count,
                    outBuf.baseAddress, outCap,
                    &outLen
                )
            }
        }
        guard status == kCCSuccess else {
            throw VideoError("Could not decrypt AES-128 HLS segment.")
        }
        out.count = outLen
        return out
    }

    /// Some CDNs wrap MPEG-TS segments with a tiny fake image/file header (e.g. PNG/GIF)
    /// while keeping valid 188-byte MPEG-TS packets immediately after. Only strip if
    /// NOT fMP4/WebM and a strict 3-packet 188-byte TS sync sequence is verified.
    private static func stripDisguisedTSPrefixIfNeeded(_ data: Data, hasInitMap: Bool) -> Data {
        guard data.count >= 564 else { return data }
        // A map usually indicates fragmented MP4, but TS can have a map too.
        // Leave mapped fragments alone unless their prefix is a PNG signature.
        if hasInitMap && !data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return data }
        // Already starts with MPEG-TS sync byte or ISO-BMFF/WebM/ID3 header: keep untouched.
        let b0 = data[0]
        if b0 == 0x47 { return data }
        if data.count >= 8 {
            let tag = String(decoding: data[4..<8], as: UTF8.self)
            if ["ftyp", "styp", "moof", "sidx", "moov"].contains(tag) { return data }
        }
        if b0 == 0x1A && data[1] == 0x45 && data[2] == 0xDF && data[3] == 0xA3 { return data } // EBML/WebM
        if b0 == 0x49 && data[1] == 0x44 && data[2] == 0x33 { return data } // ID3-prefixed TS/AAC
        let limit = min(4096, data.count - 377)
        guard limit > 0 else { return data }
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for offset in 1..<limit {
                if ptr[offset] == 0x47 && ptr[offset + 188] == 0x47 && ptr[offset + 376] == 0x47 {
                    return data.subdata(in: offset..<data.count)
                }
            }
            return data
        }
    }

    private static func guessExt(url: URL, contentType: String) -> String {
        let pathExt = url.pathExtension.lowercased()
        let known: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "ogv", "flv", "avi", "m4a", "mp3", "ogg", "opus", "wav", "flac"]
        if known.contains(pathExt) { return pathExt }
        if contentType.contains("webm") { return "webm" }
        if contentType.contains("matroska") { return "mkv" }
        if contentType.contains("quicktime") { return "mov" }
        if contentType.contains("ogg") { return "ogv" }
        if contentType.contains("mpeg") && contentType.hasPrefix("audio/") { return "mp3" }
        return "mp4"
    }
}

// MARK: - Thread-safe Progress Tracker for Concurrent Segment Downloads

private final class ConcurrentProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesReceived: Int64 = 0
    private var estimatedTotal: Int64 = 0
    private var segmentsDone: Int = 0
    private var lastReport = Date.distantPast
    private let onUpdate: @Sendable (Int64, Int64) -> Void

    init(onUpdate: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onUpdate = onUpdate
    }

    func addEstimatedTotal(_ bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock()
        estimatedTotal += bytes
        lock.unlock()
    }

    func setDirect(done: Int64, total: Int64) {
        lock.lock()
        bytesReceived = max(bytesReceived, done)
        let reportedTotal = max(estimatedTotal, total, bytesReceived)
        lock.unlock()
        onUpdate(bytesReceived, reportedTotal)
    }

    func addBytes(_ count: Int64, completedSegments: Int, totalSegments: Int) {
        lock.lock()
        bytesReceived += count
        segmentsDone += completedSegments
        let now = Date()
        let shouldReport = now.timeIntervalSince(lastReport) >= 0.15 || segmentsDone >= totalSegments
        if shouldReport { lastReport = now }
        let received = bytesReceived
        var total = estimatedTotal
        if segmentsDone > 0 && totalSegments > 0 {
            let projected = Int64((Double(received) / Double(segmentsDone) * Double(totalSegments)).rounded())
            total = max(total, projected, received)
        }
        lock.unlock()
        if shouldReport { onUpdate(received, total) }
    }
}

// MARK: - Native DASH MPD XML Parser

private final class DASHManifestParser: NSObject, XMLParserDelegate {
    struct Parsed {
        let videoReps: [NativeMediaPlan.DASHPlan.Representation]
        let audioReps: [NativeMediaPlan.DASHPlan.Representation]
        let duration: Double?
    }

    private struct TemplateSpec {
        var initialization: String?
        var media: String?
        var timescale: Double = 1
        var duration: Double?
        var startNumber: Int = 1
        var timeline: [(t: Int64?, d: Int64, r: Int)] = []
    }

    private struct Scope {
        var baseURL: URL
        var hasCustomBaseURL: Bool = false
        var contentType: String?
        var mimeType: String?
        var codecs: String?
        var lang: String?
        var template: TemplateSpec?
    }

    private let pageURL: URL
    private var duration: Double?
    private var isDynamic = false
    private var drmDetected = false
    private var stack: [Scope] = []
    private var currentElement = ""
    private var textBuffer = ""

    // Representation being built
    private var inRep = false
    private var repID = ""
    private var repWidth: Int?
    private var repHeight: Int?
    private var repBandwidth: Int?
    private var repFPS: Double?
    private var repMimeType: String?
    private var repCodecs: String?
    private var repInitSeg: NativeMediaPlan.DASHPlan.SegmentItem?
    private var repListSegs: [NativeMediaPlan.DASHPlan.SegmentItem] = []

    private var videoReps: [NativeMediaPlan.DASHPlan.Representation] = []
    private var audioReps: [NativeMediaPlan.DASHPlan.Representation] = []
    private var parseError: Error?

    private init(manifestURL: URL, pageURL: URL) {
        self.pageURL = pageURL
        self.stack = [Scope(baseURL: manifestURL)]
    }

    static func parse(data: Data, manifestURL: URL, pageURL: URL) throws -> Parsed {
        let parser = DASHManifestParser(manifestURL: manifestURL, pageURL: pageURL)
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        if let err = parser.parseError { throw err }
        if parser.drmDetected { throw VideoError("This player uses copy protection. Its video cannot be saved.") }
        if parser.isDynamic { throw VideoError("This video is live. Try again when a recording is available.") }
        return Parsed(videoReps: parser.videoReps, audioReps: parser.audioReps, duration: parser.duration)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let name = elementName.components(separatedBy: ":").last ?? elementName
        currentElement = name
        textBuffer = ""

        switch name {
        case "MPD":
            if attributeDict["type"]?.lowercased() == "dynamic" { isDynamic = true }
            if let dur = attributeDict["mediaPresentationDuration"] {
                duration = Self.parseISO8601Duration(dur)
            }
        case "ContentProtection":
            let scheme = (attributeDict["schemeIdUri"] ?? "").lowercased()
            let val = (attributeDict["value"] ?? "").lowercased()
            if scheme.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") ||
               scheme.contains("9a04f079-9840-4286-ab92-e65be0885f95") ||
               scheme.contains("94ce86fb-07ff-4f43-adb8-93d2fa968ca2") ||
               scheme.contains("mp4protection") ||
               val.contains("cenc") || val.contains("cbcs") {
                drmDetected = true
            }
        case "Period", "AdaptationSet":
            var child = stack.last!
            if let ct = attributeDict["contentType"] { child.contentType = ct.lowercased() }
            if let mt = attributeDict["mimeType"] { child.mimeType = mt.lowercased() }
            if let cc = attributeDict["codecs"] { child.codecs = cc }
            if let lg = attributeDict["lang"] { child.lang = lg }
            stack.append(child)
        case "Representation":
            var child = stack.last!
            if let mt = attributeDict["mimeType"] { child.mimeType = mt.lowercased() }
            if let cc = attributeDict["codecs"] { child.codecs = cc }
            stack.append(child)
            inRep = true
            repID = attributeDict["id"] ?? "dash-\(videoReps.count + audioReps.count + 1)"
            repWidth = attributeDict["width"].flatMap(Int.init)
            repHeight = attributeDict["height"].flatMap(Int.init)
            repBandwidth = attributeDict["bandwidth"].flatMap(Int.init)
            repFPS = Self.parseFrameRate(attributeDict["frameRate"])
            repMimeType = child.mimeType
            repCodecs = child.codecs
            repInitSeg = nil
            repListSegs = []
        case "SegmentTemplate":
            var spec = stack.last?.template ?? TemplateSpec()
            if let initTpl = attributeDict["initialization"] { spec.initialization = initTpl }
            if let mediaTpl = attributeDict["media"] { spec.media = mediaTpl }
            if let ts = attributeDict["timescale"].flatMap(Double.init), ts > 0 { spec.timescale = ts }
            if let d = attributeDict["duration"].flatMap(Double.init), d > 0 { spec.duration = d }
            if let sn = attributeDict["startNumber"].flatMap(Int.init) { spec.startNumber = sn }
            stack[stack.count - 1].template = spec
        case "S":
            if var spec = stack.last?.template, let d = attributeDict["d"].flatMap(Int64.init), d > 0 {
                let t = attributeDict["t"].flatMap(Int64.init)
                let r = attributeDict["r"].flatMap(Int.init) ?? 0
                spec.timeline.append((t, d, r))
                stack[stack.count - 1].template = spec
            }
        case "Initialization":
            if inRep, let src = attributeDict["sourceURL"],
               let url = URL(string: src, relativeTo: stack.last!.baseURL)?.absoluteURL,
               VideoSource.allowed(url, from: pageURL) {
                let br = attributeDict["range"].map { "bytes=\($0)" }
                repInitSeg = .init(url: url, byteRange: br)
            }
        case "SegmentURL":
            if inRep, let media = attributeDict["media"],
               let url = URL(string: media, relativeTo: stack.last!.baseURL)?.absoluteURL,
               VideoSource.allowed(url, from: pageURL) {
                let br = attributeDict["mediaRange"].map { "bytes=\($0)" }
                repListSegs.append(.init(url: url, byteRange: br))
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentElement == "BaseURL" { textBuffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.components(separatedBy: ":").last ?? elementName
        switch name {
        case "BaseURL":
            let raw = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty, let resolved = URL(string: raw, relativeTo: stack.last!.baseURL)?.absoluteURL,
               VideoSource.allowed(resolved, from: pageURL) {
                stack[stack.count - 1].baseURL = resolved
                stack[stack.count - 1].hasCustomBaseURL = true
            }
        case "Representation":
            let scope = stack.removeLast()
            finishRepresentation(scope: scope)
            inRep = false
        case "Period", "AdaptationSet":
            if stack.count > 1 { stack.removeLast() }
        default:
            break
        }
        currentElement = ""
        textBuffer = ""
    }

    private func finishRepresentation(scope: Scope) {
        let mime = (repMimeType ?? scope.mimeType ?? "").lowercased()
        let contentType = (scope.contentType ?? "").lowercased()
        let isVideo = contentType == "video" || mime.hasPrefix("video/") || (repHeight ?? 0) > 0
        let isAudio = contentType == "audio" || mime.hasPrefix("audio/")
        guard isVideo || isAudio else { return }
        // The manifest as a whole is bounded too: once its representations list this many
        // segments, further ones are not expanded (hundreds of large representations).
        guard totalSegments < Self.maxTotalSegments else { return }

        var initSeg = repInitSeg
        var segs = repListSegs

        if segs.isEmpty, let tpl = scope.template, let mediaTpl = tpl.media {
            if let initTpl = tpl.initialization {
                let resolvedStr = expandTemplate(initTpl, repID: repID, bandwidth: repBandwidth, number: nil, time: nil)
                if let url = URL(string: resolvedStr, relativeTo: scope.baseURL)?.absoluteURL,
                   VideoSource.allowed(url, from: pageURL) {
                    initSeg = .init(url: url, byteRange: nil)
                }
            }
            // Every number here comes from the page's manifest, and manifests are parsed while
            // the page plays (prewarm), before the owner asks for anything: no arithmetic may
            // trap (r = Int.max, t/d near Int64.max, a duration of 10^30 seconds), and one
            // representation lists at most `Self.maxSegments` segments in all.
            if !tpl.timeline.isEmpty {
                var currentTime: Int64 = 0
                var number = tpl.startNumber
                timeline: for (idx, item) in tpl.timeline.enumerated() {
                    if let t = item.t { currentTime = t }
                    let repeats: Int
                    if item.r >= 0 {
                        repeats = min(item.r, 20_000) + 1
                    } else if idx + 1 < tpl.timeline.count, let nextT = tpl.timeline[idx + 1].t, nextT > currentTime {
                        let (gap, overflow) = nextT.subtractingReportingOverflow(currentTime)
                        repeats = overflow ? 20_000 : max(1, Int(gap / item.d))
                    } else if let dur = duration {
                        let span = (dur * tpl.timescale - Double(currentTime)) / Double(item.d)
                        repeats = span.isNaN || span <= 0 ? 1 : Int(min(20_000, max(1, ceil(span))))
                    } else {
                        repeats = 1
                    }
                    for _ in 0..<min(repeats, 20_000) {
                        guard segs.count < Self.maxSegments else { break timeline }
                        let str = expandTemplate(mediaTpl, repID: repID, bandwidth: repBandwidth, number: number, time: currentTime)
                        if let url = URL(string: str, relativeTo: scope.baseURL)?.absoluteURL,
                           VideoSource.allowed(url, from: pageURL) {
                            segs.append(.init(url: url, byteRange: nil))
                        }
                        let (next, overflow) = currentTime.addingReportingOverflow(item.d)
                        if overflow { break timeline }
                        currentTime = next
                        number = number &+ 1
                    }
                }
            } else if let segDur = tpl.duration, let totalDur = duration, segDur > 0 {
                let segSeconds = segDur / tpl.timescale
                let rawCount = ceil(totalDur / segSeconds)
                let count = rawCount.isNaN ? 1 : Int(min(20_000, max(1, rawCount)))
                for n in 0..<count {
                    let num = tpl.startNumber &+ n
                    let start = Double(n) * segDur
                    let str = expandTemplate(mediaTpl, repID: repID, bandwidth: repBandwidth, number: num,
                                             time: start < 9e18 ? Int64(start) : Int64.max)
                    if let url = URL(string: str, relativeTo: scope.baseURL)?.absoluteURL,
                       VideoSource.allowed(url, from: pageURL) {
                        segs.append(.init(url: url, byteRange: nil))
                    }
                }
            }
        } else if segs.isEmpty, scope.hasCustomBaseURL {
            // Single-file BaseURL representation
            if VideoSource.allowed(scope.baseURL, from: pageURL) {
                segs.append(.init(url: scope.baseURL, byteRange: nil))
            }
        }

        guard !segs.isEmpty else { return }
        totalSegments += segs.count
        let ext = mime.contains("webm") ? "webm" : (isAudio && !isVideo ? "m4a" : "mp4")
        let rep = NativeMediaPlan.DASHPlan.Representation(
            id: repID,
            isVideo: isVideo,
            isAudio: isAudio,
            width: repWidth,
            height: repHeight,
            bandwidth: repBandwidth,
            fps: repFPS,
            codec: repCodecs ?? scope.codecs ?? (isVideo ? "h264" : "aac"),
            ext: ext,
            language: scope.lang,
            initSegment: initSeg,
            mediaSegments: segs
        )
        if isVideo { videoReps.append(rep) } else if isAudio { audioReps.append(rep) }
    }

    /// The most segments one representation may list (a manifest can repeat <S> elements without end).
    private static let maxSegments = 100_000
    /// The most segments all representations of a manifest may list together.
    private static let maxTotalSegments = 400_000
    private var totalSegments = 0

    private func expandTemplate(_ template: String, repID: String, bandwidth: Int?, number: Int?, time: Int64?) -> String {
        var s = template.replacingOccurrences(of: "$$", with: "\u{0000}")
        s = s.replacingOccurrences(of: "$RepresentationID$", with: repID)
        if let bandwidth { s = s.replacingOccurrences(of: "$Bandwidth$", with: String(bandwidth)) }
        if let number {
            s = replaceFormattedToken(s, name: "Number", value: Int64(number))
        }
        if let time {
            s = replaceFormattedToken(s, name: "Time", value: time)
        }
        return s.replacingOccurrences(of: "\u{0000}", with: "$")
    }

    private func replaceFormattedToken(_ input: String, name: String, value: Int64) -> String {
        var result = input.replacingOccurrences(of: "$\(name)$", with: String(value))
        let pattern = "\\$\(name)%0(\\d+)d\\$"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        while let match = regex.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
              let fullRange = Range(match.range, in: result),
              let widthRange = Range(match.range(at: 1), in: result),
              let width = Int(result[widthRange]) {
            // The width comes from the manifest: "$Number%0999999999d$" must not allocate a gigabyte.
            let formatted = String(format: "%0\(min(width, 32))lld", value)
            result.replaceSubrange(fullRange, with: formatted)
        }
        return result
    }

    private static func parseISO8601Duration(_ raw: String) -> Double? {
        let pattern = #"^P(?:(\d+)D)?T?(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return nil }
        func group(_ i: Int) -> Double {
            guard let r = Range(m.range(at: i), in: raw) else { return 0 }
            return Double(raw[r]) ?? 0
        }
        let total = group(1) * 86400 + group(2) * 3600 + group(3) * 60 + group(4)
        return total > 0 ? total : nil
    }

    private static func parseFrameRate(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.contains("/") {
            let p = raw.split(separator: "/")
            if p.count == 2, let n = Double(p[0]), let d = Double(p[1]), d > 0 { return n / d }
        }
        return Double(raw)
    }
}
