import AppKit
import WebKit

/// Starts a click-to-play player out of sight so its stream is known before the
/// user presses play. Many streaming sites only put a poster and a lazy iframe on
/// the page; the stream address appears after the player's own (often obfuscated)
/// scripts run. The probe hosts that player in a hidden, muted web view sharing the
/// tab's data store, presses its play controls with trusted input, and returns the
/// manifests VideoSniffer captured there.
///
/// Nothing reaches the screen: the web view lives in a borderless window past the
/// right edge of every display (like headless agent windows), popups are refused and
/// the hidden page can't navigate away from the player.
@MainActor
final class VideoEmbedProbe: NSObject, WKNavigationDelegate, WKUIDelegate {
    enum Target {
        /// A player document embedded in `page` (iframe `src`/`data-src`).
        case embed(URL)
        /// The page itself (a custom player that waits for a click).
        case page
    }

    /// Keeps the hidden player alive while a capture, preview or download uses its
    /// web view (frame fetch fallback). The window closes when the last lease goes.
    final class Lease: @unchecked Sendable {
        private let probe: VideoEmbedProbe
        fileprivate init(_ probe: VideoEmbedProbe) { self.probe = probe }
        deinit {
            let probe = self.probe
            DispatchQueue.main.async { MainActor.assumeIsolated { probe.close() } }
        }
    }

    struct Result {
        let candidates: [VideoSource.SniffedCandidate]
        /// The player document's own title (often cleaner than the hosting page's).
        let title: String?
    }

    private static var active = 0
    private static let maxActive = 3

    private let target: Target
    private let page: URL
    private let webView: WKWebView
    private let window: NSWindow
    private var mainLoads = 0
    private var loaded = false
    private var closed = false

    private init(target: Target, page: URL, store: WKWebsiteDataStore) {
        self.target = target
        self.page = page
        let group = WebEngine.shared.privateGroup(of: store)
        let configuration = WebEngine.shared.makeConfiguration(isPrivate: group != nil, group: group ?? .user)
        configuration.websiteDataStore = store
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // A player going full screen would take the hidden window to a Space of its own.
        configuration.preferences.isElementFullscreenEnabled = false
        if configuration.preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            configuration.preferences.setValue(false, forKey: "allowsPictureInPictureMediaPlayback")
        }
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        webView = WKWebView(frame: frame, configuration: configuration)
        AgentHeadless.ignoreOcclusion(webView)   // fully off-screen: WebKit would otherwise stop the page
        window = NSWindow(contentRect: NSRect(origin: AgentHeadless.offscreenOrigin, size: frame.size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.ignoresCycle, .transient]
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.contentView = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        WebKitPrivate.setPageMuted(webView, true)
        window.setFrameOrigin(AgentHeadless.offscreenOrigin)
        window.orderBack(nil)
        WebFeatureFlags.setOffscreen(true, for: webView)
    }

    /// Captured streams of the player, best first. Throws when the player shows no
    /// stream within `timeout`, or only a copy-protected or live one.
    static func capture(_ target: Target, page: URL, store: WKWebsiteDataStore,
                        timeout: TimeInterval = 25) async throws -> Result {
        guard active < maxActive else { throw VideoError("Kite is already preparing other videos. Try again in a moment.") }
        active += 1
        defer { active -= 1 }
        let probe = VideoEmbedProbe(target: target, page: page, store: store)
        do {
            let found = try await withTaskCancellationHandler {
                try await probe.run(timeout: timeout)
            } onCancel: {
                Task { @MainActor in probe.close() }
            }
            await probe.webView.setAllMediaPlaybackSuspended(true)
            var title: String?
            if case .embed(let url) = probe.target,
               let frame = await AgentFrames.subframes(probe.webView, limit: 24).first(where: { $0.info.request.url == url }) {
                title = try? await probe.webView.callAsyncJavaScript("return document.title", arguments: [:], in: frame.info,
                                                                    contentWorld: .defaultClient) as? String
                title = VideoSource.cleanTitle(title, host: url.host)
            }
            let lease = Lease(probe)
            return Result(candidates: found.map { candidate in
                var candidate = candidate
                candidate.keepAlive = lease
                return candidate
            }, title: title)
        } catch {
            probe.close()
            throw error
        }
    }

    /// Starts the player of each server in turn (the next one when the previous has
    /// shown nothing for `stagger` seconds, at most three at once) and returns the first
    /// that reveals a stream.
    static func captureFirst(_ urls: [URL], page: URL, store: WKWebsiteDataStore,
                             timeout: TimeInterval, stagger: TimeInterval = 8) async throws -> Result {
        enum Outcome { case found(Result), failed(Error), tick }
        guard !urls.isEmpty else { throw VideoError("This player did not start a downloadable video.") }
        if urls.count == 1 { return try await capture(.embed(urls[0]), page: page, store: store, timeout: timeout) }
        return try await withThrowingTaskGroup(of: Outcome.self) { group in
            var next = 0, running = 0
            var lastError: Error?, finalError: Error?
            func launch() {
                let url = urls[next]
                next += 1
                running += 1
                group.addTask { @MainActor in
                    do { return .found(try await capture(.embed(url), page: page, store: store, timeout: timeout)) }
                    catch {
                        return .failed(error)
                    }
                }
            }
            func scheduleTick() {
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(stagger * 1_000_000_000))
                    return .tick
                }
            }
            launch()
            scheduleTick()
            while let outcome = try await group.next() {
                switch outcome {
                case .found(let result):
                    group.cancelAll()
                    return result
                case .failed(let error):
                    running -= 1
                    lastError = error
                    let message = error.localizedDescription.lowercased()
                    if message.contains("copy protect") || message.contains("is live") { finalError = error }
                    if next < urls.count { launch() } else if running == 0 { group.cancelAll() }
                case .tick:
                    if next < urls.count {
                        if running < 3 { launch() }
                        if next < urls.count { scheduleTick() }
                    }
                }
                if running == 0 && next >= urls.count { break }
            }
            throw finalError ?? lastError ?? VideoError("This player did not start a downloadable video.")
        }
    }

    fileprivate func close() {
        guard !closed else { return }
        closed = true
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        window.orderOut(nil)
        window.close()
    }

    private func load() {
        switch target {
        case .page:
            webView.load(URLRequest(url: page))
        case .embed(let url):
            // The player runs inside a document of the page's own origin, as on the
            // site: same Referer, ancestor origin and third-party cookie context.
            let source = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
            <style>html,body{margin:0;height:100%;overflow:hidden;background:#000}iframe{position:fixed;inset:0;width:100%;height:100%;border:0}</style>
            </head><body><iframe src="\(source)" allow="autoplay; fullscreen; encrypted-media; picture-in-picture" allowfullscreen></iframe></body></html>
            """
            webView.loadHTMLString(html, baseURL: page)
        }
    }

    private func run(timeout: TimeInterval) async throws -> [VideoSource.SniffedCandidate] {
        load()
        let start = ProcessInfo.processInfo.systemUptime
        var firstFound: TimeInterval?
        var lastNudge: TimeInterval = -10
        var playingSince: TimeInterval?
        while true {
            try await Task.sleep(nanoseconds: 200_000_000)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            let now = ProcessInfo.processInfo.systemUptime - start
            let frames: [WKFrameInfo?] = [nil] + (await AgentFrames.subframes(webView, limit: 24)).map(\.info)
            var found: [VideoSource.SniffedCandidate] = []
            var drm = false
            for frame in frames {
                guard let capture = await VideoSniffer.read(from: webView, frame: frame) else { continue }
                if capture.drmDetected { drm = true }
                let frameURL = URL(string: capture.frameURL) ?? frame?.request.url ?? page
                for stream in capture.streams where stream.kind != "audio" {
                    guard let url = URL(string: stream.url), VideoSource.allowed(url, from: page) else { continue }
                    found.append(VideoSource.SniffedCandidate(
                        url: url, kind: stream.kind, manifest: stream.manifest, headers: stream.headers,
                        frameURL: frameURL, contentLength: stream.contentLength, timestamp: stream.timestamp,
                        isDRM: stream.isDRM || capture.drmDetected, isLive: stream.isLive,
                        webView: webView, frameInfo: frame))
                }
            }
            let usable = found.filter { !$0.isDRM && !$0.isLive }.sorted {
                $0.priority != $1.priority ? $0.priority > $1.priority : $0.timestamp > $1.timestamp
            }
            if !usable.isEmpty {
                let first = firstFound ?? now
                firstFound = first
                // A stream counts once the player actually receives its media: a server whose
                // playlist loads but whose segments are refused (a dead mirror) is no download.
                if await mediaFlows(frames) {
                    // A media playlist or file may come first; its master playlist follows at once.
                    if usable.contains(where: { $0.kind == "hls-master" || $0.kind == "dash" }) || now - first >= 1.2 { return usable }
                } else if now - first >= 10 {
                    throw VideoError("This player's stream did not load.")
                }
                if now - lastNudge >= 1.2 {
                    lastNudge = now
                    await nudge(frames)
                }
                continue
            }
            if drm || found.contains(where: \.isDRM) {
                throw VideoError("This player uses copy protection. Its video cannot be saved.")
            }
            if found.contains(where: \.isLive) {
                throw VideoError("This video is live. Try again when a recording is available.")
            }
            if now >= timeout {
                throw VideoError("This player did not start a downloadable video.")
            }
            if (loaded || now > 1.5) && now - lastNudge >= 1.2 {
                lastNudge = now
                if await nudge(frames) {
                    let since = playingSince ?? now
                    playingSince = since
                    // Playing for a while and still no stream: this server's video isn't one Kite can read.
                    if now - since >= 10 { throw VideoError("This player did not start a downloadable video.") }
                } else {
                    playingSince = nil
                }
            }
        }
    }

    /// Whether a video in some frame has buffered media.
    private func mediaFlows(_ frames: [WKFrameInfo?]) async -> Bool {
        let script = "return [...document.querySelectorAll('video, audio')].some(v => v.readyState >= 2 || (v.buffered.length > 0 && v.buffered.end(v.buffered.length - 1) > 0.2))"
        for frame in frames {
            if (try? await webView.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .defaultClient) as? Bool) == true { return true }
        }
        return false
    }

    /// Starts muted playback in every frame and presses the player's play control.
    /// Clicks stop once a video plays (a further click would pause it).
    /// Returns whether a video plays in some frame.
    @discardableResult
    private func nudge(_ frames: [WKFrameInfo?]) async -> Bool {
        let script = #"""
        const videos = [...document.querySelectorAll('video')];
        let playing = false;
        for (const v of videos) {
          v.muted = true;
          if (!v.paused && !v.ended) { playing = true; continue; }
          try { const p = v.play(); if (p && p.catch) p.catch(() => {}); } catch {}
        }
        if (playing) return {playing: true, target: null};
        const selector = '.vjs-big-play-button, .jw-display-icon-display, .jw-icon-display, .plyr__control--overlaid, ' +
          '.fp-play, .mejs__overlay-button, .art-control-play, .dplayer-mobile-play, [class*="play-button" i], [class*="play-btn" i], ' +
          '[class*="playbtn" i], [class*="play_btn" i], [class*="big-play" i], [class*="poster" i], [id*="play" i], ' +
          '[aria-label*="play" i], [title*="play" i], button[class*="play" i]';
        let best = null, bestScore = 0;
        const cx = innerWidth / 2, cy = innerHeight / 2;
        for (const el of document.querySelectorAll(selector)) {
          const r = el.getBoundingClientRect();
          if (r.width < 16 || r.height < 16 || r.bottom < 0 || r.right < 0 || r.top > innerHeight || r.left > innerWidth) continue;
          const style = getComputedStyle(el);
          if (style.visibility === 'hidden' || style.display === 'none' || Number(style.opacity) === 0 || style.pointerEvents === 'none') continue;
          const label = ((el.getAttribute('aria-label') || '') + ' ' + (el.title || '') + ' ' + el.className + ' ' + el.id).toLowerCase();
          if (/pause|playlist|display-name|player-?name|next|prev/.test(label) && !/play-?button|big-?play/.test(label)) continue;
          const distance = Math.hypot(r.left + r.width / 2 - cx, r.top + r.height / 2 - cy);
          const score = 1 / (1 + distance / 200) + Math.min(r.width * r.height, 200000) / 400000;
          if (score > bestScore) { best = el; bestScore = score; }
        }
        if (!best) return {playing: false, target: null};
        const r = best.getBoundingClientRect();
        if (window === top) return {playing: false, target: {x: r.left + r.width / 2, y: r.top + r.height / 2, vw: innerWidth}};
        try { best.click(); } catch {}
        return {playing: false, target: null};
        """#
        var mainTarget: (CGPoint, Double)?
        var playing = false
        for frame in frames {
            guard let result = try? await webView.callAsyncJavaScript(script, arguments: [:], in: frame,
                                                                      contentWorld: .defaultClient) as? [String: Any] else { continue }
            if result["playing"] as? Bool == true { playing = true }
            if frame == nil, let target = result["target"] as? [String: Any],
               let x = target["x"] as? Double, let y = target["y"] as? Double {
                mainTarget = (CGPoint(x: x, y: y), target["vw"] as? Double ?? 0)
            }
        }
        guard !playing, !closed, webView.window != nil else { return playing }
        switch target {
        case .embed:
            // The player fills the hidden view; its play control sits in the middle.
            AgentInput.click(webView, at: webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil))
        case .page:
            if let (point, width) = mainTarget {
                AgentInput.click(webView, at: AgentInput.windowPoint(webView, css: point, viewportWidth: width))
            }
        }
        return false
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        guard ["http", "https", "about", "data", "blob"].contains(scheme) else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame != false {
            // The hidden page stays on the player: only its first load (and redirects of it).
            mainLoads += 1
            decisionHandler(mainLoads == 1 ? .allow : .cancel)
            return
        }
        // An ad link clicked inside the player must not replace the player's frame.
        if action.navigationType == .linkActivated { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { close() }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) { completionHandler() }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) { completionHandler(false) }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) { completionHandler(nil) }
}
