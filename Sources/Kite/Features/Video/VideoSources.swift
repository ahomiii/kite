import Foundation
import WebKit

/// Source alternatives on one player are quality choices for the same video.
struct VideoSource: Decodable {
    struct Location: Decodable, Hashable {
        let url: URL
        let height: Int?
    }
    struct SniffedCandidate {
        let url: URL
        let kind: String            // "hls-master", "hls-media", "dash", "video", "audio"
        let manifest: String?
        let headers: [String: String]?
        let frameURL: URL
        let contentLength: Int64?
        let timestamp: Double
        let isDRM: Bool
        let isLive: Bool
        weak var webView: WKWebView?
        let frameInfo: WKFrameInfo?
        /// Owner of a hidden player's web view (VideoEmbedProbe), kept while this capture is used.
        var keepAlive: AnyObject? = nil

        var priority: Int {
            switch kind {
            case "hls-master": return 4
            case "dash": return 3
            case "hls-media": return 2
            case "video": return 1
            default: return 0
            }
        }
    }
    var title: String?
    var locations: [Location]
    var fallbackLocations: [Location]?
    var protected: Bool
    let live: Bool
    let playing: Bool
    var publishedLink: Bool?
    var documentOnly: Bool?
    var objectURL: String?
    var ownsObjectURL: Bool?
    var embedPlaceholder: Bool?
    /// Other servers the page offers for the same player ("Player 2", "Server 3"…).
    var alternateEmbeds: [URL]?
    var loadedAudio: Bool?
    var objectHeight: Int?
    var blob: WebVideoBlob?
    var frameURL: URL?
    var capturedKind: String?
    var inlineManifest: String?
    var capturedHeaders: [String: String]?
    var sniffedFallbacks: [SniffedCandidate]?
    weak var webView: WKWebView?
    var frameInfo: WKFrameInfo?
    enum CodingKeys: String, CodingKey {
        case title, locations, fallbackLocations, protected, live, playing, publishedLink, documentOnly, objectURL, ownsObjectURL, objectHeight, embedPlaceholder, loadedAudio, alternateEmbeds
    }

    struct CacheKey: Hashable {
        struct Capture: Hashable {
            let url: URL
            let kind: String
            let manifest: String?
            let headers: [String: String]?
            let frame: URL
            let protected: Bool
            let live: Bool
        }
        let title: String?
        let locations: [Location]
        let fallbacks: [Location]
        let frame: URL?
        let captures: [Capture]
        let documentOnly: Bool
        let published: Bool
        let loadedAudio: Bool?
    }

    var cacheKey: CacheKey {
        var captures = (sniffedFallbacks ?? []).map {
            CacheKey.Capture(url: $0.url, kind: $0.kind, manifest: $0.manifest, headers: $0.headers,
                             frame: $0.frameURL, protected: $0.isDRM, live: $0.isLive)
        }
        if let capturedKind, let url = locations.first?.url {
            captures.append(.init(url: url, kind: capturedKind, manifest: inlineManifest, headers: capturedHeaders,
                                  frame: frameURL ?? url, protected: protected, live: live))
        }
        return CacheKey(title: title, locations: locations, fallbacks: fallbackLocations ?? [], frame: frameURL,
                        captures: captures, documentOnly: documentOnly == true, published: publishedLink == true,
                        loadedAudio: loadedAudio)
    }

    /// All host URLs whose cookies may be needed to inspect/download this source.
    func cookieContextURLs(page: URL) -> [URL] {
        var urls: [URL] = [page]
        if let frameURL { urls.append(frameURL) }
        urls.append(contentsOf: locations.map(\.url))
        if let fallbackLocations { urls.append(contentsOf: fallbackLocations.map(\.url)) }
        if let sniffedFallbacks {
            urls.append(contentsOf: sniffedFallbacks.map(\.url))
            urls.append(contentsOf: sniffedFallbacks.map(\.frameURL))
        }
        return urls
    }

    static func webURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        return ["https", "http"].contains(url.scheme?.lowercased()) && url.host != nil && url.user == nil && url.password == nil
    }

    /// Do not follow a public page's explicit media references into a local
    /// network. A user visiting a local media server can still download from it.
    static func allowed(_ url: URL?, from page: URL) -> Bool {
        guard webURL(url), let target = url?.host, let origin = page.host else { return false }
        return !localHost(target) || localHost(origin)
    }

    private static func localHost(_ value: String) -> Bool {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        func localIPv4(_ bytes: [UInt8]) -> Bool {
            let a = bytes[0], b = bytes[1]
            return a == 0 || a == 10 || a == 127 || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b)) || a >= 224
        }
        var v4 = in_addr()
        if inet_aton(host, &v4) == 1 { return withUnsafeBytes(of: v4) { localIPv4(Array($0)) } }
        var v6 = in6_addr()
        let literal = host.components(separatedBy: "%")[0]
        if inet_pton(AF_INET6, literal, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return localIPv4(Array(bytes.suffix(4)))
            }
            return bytes.prefix(12).allSatisfy { $0 == 0 } || bytes[0] & 0xfe == 0xfc || bytes[0] == 0xff
                || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
        }
        return !host.contains(".")
    }

    /// Clean a raw page/video title (strip unread badges like "(3) " and site suffixes like " - YouTube").
    static func cleanTitle(_ raw: String?, host: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        text = text.replacingOccurrences(of: #"^(?:\(\d+\)|\[\d+\])\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let host { text = Tab.arcTrimSiteName(text, host: host) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isGenericLabel(text) else { return nil }
        return String(text.prefix(180))
    }

    private static let genericLabels: Set<String> = [
        "video", "video player", "youtube video player", "player", "html5 video",
        "media player", "advertisement", "ad", "play", "video playback", "untitled"
    ]

    static func isGenericLabel(_ text: String) -> Bool {
        genericLabels.contains(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private struct PageScan: Decodable {
        let pageTitle: String?
        var players: [VideoSource]
    }

    @MainActor static func onPage(_ web: WKWebView, page: URL) async throws -> [VideoSource] {
        let script = #"""
        const players = [], seen = new Set();
        const GENERIC = new Set(['video', 'video player', 'youtube video player', 'player', 'html5 video', 'media player', 'advertisement', 'ad', 'play', 'video playback', 'untitled']);
        function norm(s) { return (s || '').replace(/\s+/g, ' ').trim(); }
        function isGeneric(s) { return !s || GENERIC.has(s.toLowerCase()); }
        function cleanTitle(raw, host) {
          let t = norm(raw).replace(/^(?:\(\d+\)|\[\d+\])\s+/, '').trim();
          if (!t) return '';
          if (host) {
            const labels = host.toLowerCase().split('.').slice(0, -1).filter(l => l && l !== 'www' && l.length > 1);
            for (const sep of [' - ', ' | ', ' — ', ' – ', ' · ', ' :: ']) {
              const i = t.lastIndexOf(sep);
              if (i <= 0) continue;
              const tail = t.slice(i + sep.length).toLowerCase().replace(/[^a-z0-9]/g, '');
              const head = t.slice(0, i).trim();
              if (head && labels.some(l => l.replace(/[^a-z0-9]/g, '') === tail)) { t = head; break; }
            }
          }
          return isGeneric(t) ? '' : t.slice(0, 180);
        }
        function bestDocTitle(doc) {
          const host = doc.location?.hostname || '';
          const candidates = [];
          // Title elements of sites a private build adds (VideoPolicy.sites); none in public builds.
          for (const site of siteTitles) {
            if (!new RegExp(site.host, 'i').test(host)) continue;
            for (const sel of site.selectors) {
              const el = doc.querySelector(sel);
              if (el && norm(el.textContent)) candidates.push(el.textContent);
            }
            const metaTitle = doc.querySelector('meta[name="title"]')?.content;
            if (metaTitle) candidates.push(metaTitle);
          }
          const og = doc.querySelector('meta[property="og:title"]')?.content;
          if (og) candidates.push(og);
          const tw = doc.querySelector('meta[name="twitter:title"]')?.content;
          if (tw) candidates.push(tw);
          if (doc.title) candidates.push(doc.title);
          for (const c of candidates) {
            const cleaned = cleanTitle(c, host);
            if (cleaned) return cleaned;
          }
          return '';
        }
        const topPageTitle = bestDocTitle(document) || null;
        function scan(doc, depth) {
          if (depth > 6 || seen.has(doc) || seen.size >= 32) return;
          seen.add(doc);
          // Web components can host normal players in open shadow roots.
          const roots = [doc];
          let inspected = 0;
          for (const root of roots) {
            const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
            while (inspected < 8000 && roots.length < 48 && walker.nextNode()) {
              inspected++;
              if (walker.currentNode.shadowRoot) roots.push(walker.currentNode.shadowRoot);
            }
          }
          function elements(selector, limit) {
            const result = [];
            for (const root of roots) {
              for (const node of root.querySelectorAll(selector)) {
                result.push(node);
                if (result.length === limit) return result;
              }
            }
            return result;
          }
          const docTitle = bestDocTitle(doc);
          const videos = elements('video', 64);
          const loaded = videos.filter(v => v.srcObject || v.currentSrc || v.src);
          const manifests = doc.defaultView.performance.getEntriesByType('resource')
            .map(r => r.name)
            .filter(u => /\.(?:m3u8|mpd)(?:$|[?#])|[?&](?:format|type)=(?:m3u8|mpd)(?:&|$)/i.test(u));
          for (const [index, v] of videos.entries()) {
            const locations = [];
            const fallbackLocations = [];
            function addTo(list, raw, height) {
              if (!raw) return;
              let url;
              try { url = new URL(raw, doc.baseURI).href; } catch { return; }
              if (!url || !/^https?:\/\//i.test(url) || list.some(l => l.url === url) || list.length >= 16) return;
              list.push({url, height: Number(height) > 0 ? Number(height) : null});
            }
            for (const s of v.querySelectorAll('source')) {
              const label = s.getAttribute('size') || s.getAttribute('res') || s.getAttribute('label') || s.dataset.quality || s.dataset.res || s.title || '';
              addTo(locations, s.src || s.dataset.src, label.match(/\d{2,5}/)?.[0] || (s.src === v.currentSrc ? v.videoHeight : null));
            }
            addTo(locations, v.currentSrc || v.src || v.dataset.src || v.dataset.hls || v.dataset.mpd, v.videoHeight);
            const documentOnly = !locations.length;
            if (documentOnly) {
              addTo(locations, doc.URL, null);
              if ((videos.length === 1 || (loaded.length === 1 && loaded[0] === v)) && manifests.length) {
                // Keep detected manifests as fallback for custom HLS/DASH players
                // while letting yt-dlp's site extractor inspect the watch page first.
                const urls = [...new Set(manifests)].reverse();
                const masters = urls.filter(u => /(?:master|manifest|multivariant|playlist)[^/]*\.m3u8(?:[?#]|$)|\.mpd(?:[?#]|$)/i.test(u));
                const ordered = [...masters, ...urls.filter(u => !masters.includes(u))];
                for (const m of ordered.slice(0, 3)) addTo(fallbackLocations, m, null);
              }
            }
            const explicitLabel = [v.getAttribute('aria-label'), v.title, v.closest('figure')?.querySelector('figcaption')?.textContent]
              .map(norm).find(t => !isGeneric(t));
            const singleOrMain = videos.length === 1 || (loaded.length === 1 && loaded[0] === v) || (!v.paused && !v.ended);
            const title = explicitLabel || (singleOrMain ? docTitle : '') || decodeName(locations[0]?.url) || (documentOnly ? '' : ('Video ' + (index + 1)));
            const file = v.srcObject instanceof doc.defaultView.Blob && !v.mediaKeys && !v.webkitKeys ? v.srcObject : null;
            players.push({title: title ? title.slice(0, 180) : null, locations,
                          fallbackLocations: fallbackLocations.length ? fallbackLocations : null,
                          loadedAudio: v.readyState >= 1 && v.audioTracks && locations.length === 1 &&
                            locations[0].url === v.currentSrc ? v.audioTracks.length > 0 : null,
                          documentOnly, protected: !!(v.mediaKeys || v.webkitKeys),
                          file, objectURL: v.currentSrc.startsWith('blob:') ? v.currentSrc : null, objectHeight: v.videoHeight || null,
                          live: v.duration === Infinity, playing: !v.paused && !v.ended});
          }
          // A publisher may name the media in markup even when the URL is opaque.
          // These candidates still have to resolve to a direct file or a media manifest.
          const mediaName = /\.(?:mp4|m4v|mov|webm|mkv|ogv|ogg|avi|mpg|mpeg|m3u8|mpd)$/i;
          const mediaType = /^(?:video\/[\w.+-]+|application\/(?:vnd\.apple\.mpegurl|x-mpegurl|dash\+xml))$/i;
          const published = new Set();
          function addPublished(raw, label, declaredMedia, filename) {
            if (typeof raw !== 'string' || !raw.trim() || published.size >= 64) return;
            let u;
            try { u = new URL(raw, doc.baseURI); } catch { return; }
            if (!['https:', 'http:'].includes(u.protocol) || u.username || u.password ||
                !(declaredMedia || mediaName.test(filename || '') || mediaName.test(u.pathname))) return;
            if (doc.location.protocol === 'https:' && u.protocol === 'http:') u.protocol = 'https:';
            u.hash = '';
            // Ignore in-page #anchor links that resolve back to the HTML document itself
            // (e.g. Wikimedia File:Foo.ogv pages with <a href="#bodyContent">Jump to content</a>).
            if (u.origin === doc.location.origin && u.pathname === doc.location.pathname && u.search === doc.location.search) return;
            if (published.has(u.href)) return;
            published.add(u.href);
            const name = (filename || '').split(/[\\/]/).pop().replace(mediaName, '') || decodeName(u.href) || docTitle || 'Video';
            const title = !label || /^(download$|mirror\b)/i.test(label) ? name : label;
            players.push({title: title.slice(0, 180), locations: [{url: u.href}], publishedLink: true,
                          protected: false, live: false, playing: false});
          }
          if (!videos.some(v => v.mediaKeys || v.webkitKeys)) {
            for (const node of elements('a[href], embed[src], object[data]', 1500)) {
              const type = (node.getAttribute('type') || '').split(';')[0].trim();
              const raw = node.href || node.src || node.data;
              const filename = node.getAttribute('download');
              if (typeof raw !== 'string' || !raw || !(mediaType.test(type) || mediaName.test(filename || '') || mediaName.test(raw.split(/[?#]/)[0]))) continue;
              if (node.getClientRects().length === 0 || node.closest('[hidden], [aria-hidden="true"]') ||
                  doc.defaultView.getComputedStyle(node).visibility !== 'visible') continue;
              const label = norm(node.getAttribute('aria-label') || node.title || node.innerText || '');
              addPublished(raw, label, mediaType.test(type), filename);
            }
            // VideoObject.contentUrl identifies the media itself. embedUrl identifies a player.
            let budget = 256 * 1024, visited = 0;
            function readObject(value, depth) {
              if (!value || typeof value !== 'object' || depth > 12 || ++visited > 512) return;
              const types = [].concat(value['@type'] || []);
              if (types.some(t => typeof t === 'string' && /^(?:https?:\/\/schema\.org\/)?VideoObject$/.test(t))) {
                addPublished(value.contentUrl, typeof value.name === 'string' ? norm(value.name) : '', true, '');
              }
              for (const child of Object.values(value)) {
                if (visited >= 512) break;
                readObject(child, depth + 1);
              }
            }
            for (const script of elements('script[type="application/ld+json"]', 16)) {
              const json = script.textContent || '';
              if (json.length > budget || visited >= 512) continue;
              budget -= json.length;
              try { readObject(JSON.parse(json), 0); } catch {}
            }
            const ogType = (doc.querySelector('meta[property="og:video:type"]')?.content || '').split(';')[0].trim();
            for (const meta of elements('meta[property="og:video"], meta[property="og:video:url"], meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]', 8)) {
              const content = meta.getAttribute('content') || '';
              if (content) addPublished(content, docTitle, mediaType.test(ogType), '');
            }
          }
          // Server switchers ("Player 1 / Player 2") name each server's player document.
          const servers = [];
          for (const node of elements('[data-player-url], [data-embed-url], [data-embed], [data-video-url], [data-server-url]', 24)) {
            const raw = node.dataset.playerUrl || node.dataset.embedUrl || node.dataset.embed || node.dataset.videoUrl || node.dataset.serverUrl;
            try {
              const url = new URL(raw, doc.baseURI);
              if (/^https?:$/.test(url.protocol) && !servers.includes(url.href)) servers.push(url.href);
            } catch {}
          }
          for (const frame of elements('iframe', 32)) {
            try {
              const current = frame.getAttribute('src')?.trim();
              const lazy = frame.dataset.src || frame.dataset.lazySrc;
              const player = frame.allowFullscreen || /autoplay|fullscreen/.test(frame.allow);
              if (player && lazy && (!current || current === 'about:blank' || frame.src === new URL(lazy, doc.baseURI).href)) {
                const url = new URL(current && current !== 'about:blank' ? current : lazy, doc.baseURI);
                if (/^https?:$/.test(url.protocol)) {
                  const alternates = servers.filter(s => s !== url.href).slice(0, 6);
                  players.push({title: cleanTitle(frame.title, '') || docTitle || url.host, locations: [{url: url.href}],
                                alternateEmbeds: alternates.length ? alternates : null,
                                embedPlaceholder: true, documentOnly: true, protected: false, live: false, playing: false});
                }
              }
              if (useFrameLinks && frame.contentDocument) scan(frame.contentDocument, depth + 1);
              else if (useFrameLinks && current && /^https?:/.test(frame.src) && player) {
                players.push({title: cleanTitle(frame.title, '') || new URL(frame.src).host, locations: [{url: frame.src}],
                              documentOnly: true, protected: false, live: false, playing: false});
              }
            } catch {}
          }
        }
        function decodeName(url) {
          try {
            const u = new URL(url);
            const seg = decodeURIComponent(u.pathname.split('/').pop() || '');
            if (!/\.[a-z0-9]{2,5}$/i.test(seg)) return '';
            return seg.replace(/\.[a-z0-9]{2,5}$/i, '');
          } catch { return ''; }
        }
        // A page's load event doesn't wait for a player frame whose address a script set: right after it,
        // the frame is still empty. Wait for the frame's own load, at most until 2 s after the page's.
        // (Later an empty frame is one that was blocked.)
        const sinceLoad = performance.now() - (performance.getEntriesByType('navigation')[0]?.loadEventEnd || -1e9);
        const starting = sinceLoad >= 2000 ? [] : [...document.querySelectorAll('iframe[src]')].filter(f => {
          try {
            return (f.allowFullscreen || /autoplay|fullscreen/.test(f.allow)) && /^https?:/.test(f.src) && f.contentDocument?.URL === 'about:blank';
          } catch { return false; }
        });
        if (starting.length) {
          const loads = starting.map(f => new Promise(resolve => f.addEventListener('load', resolve, {once: true})));
          await Promise.race([Promise.all(loads), new Promise(resolve => setTimeout(resolve, 2000 - sinceLoad))]);
        }
        scan(document, 0);
        const selected = players.sort((a,b) => Number(!!a.publishedLink)-Number(!!b.publishedLink) || Number(b.playing)-Number(a.playing)).slice(0, 64);
        // Lease the immutable file selected in this snapshot. Native ownership
        // revokes only URLs created here when the picker or transfer releases them.
        for (const player of selected) {
          if (player.file) {
            player.objectURL = URL.createObjectURL(player.file);
            player.ownsObjectURL = true;
          }
          delete player.file;
        }
        return JSON.stringify({pageTitle: topPageTitle, players: selected});
        """#
        func read(frame: WKFrameInfo?) async throws -> PageScan {
            let json = try await web.callAsyncJavaScript(script, arguments: ["useFrameLinks": !AgentFrames.available, "siteTitles": VideoPolicy.titleSelectors], in: frame, contentWorld: FeatureWorld.world) as? String
            var scan = try JSONDecoder().decode(PageScan.self, from: Data((json ?? #"{"players":[]}"#).utf8))
            let fURL = frame?.request.url ?? page
            for i in scan.players.indices {
                scan.players[i].frameURL = fURL
                scan.players[i].webView = web
                scan.players[i].frameInfo = frame
                if let url = scan.players[i].objectURL {
                    scan.players[i].blob = WebVideoBlob(web: web, frame: frame, page: page, url: url, ownsURL: scan.players[i].ownsObjectURL == true)
                }
            }
            return scan
        }
        /// A subframe of a Chromium tab (no WKFrameInfo there): read in Kite's isolated world of that frame.
        func read(chromium: ChromiumWebView, frameId: Int, url: URL) async throws -> PageScan {
            let json = try await chromium.callAsync(script, arguments: ["useFrameLinks": !AgentFrames.available, "siteTitles": VideoPolicy.titleSelectors],
                                                    frame: .chromium(extensionFrameId: frameId, engineFrame: nil),
                                                    world: PageWorld(FeatureWorld.world)) as? String
            var scan = try JSONDecoder().decode(PageScan.self, from: Data((json ?? #"{"players":[]}"#).utf8))
            for i in scan.players.indices {
                scan.players[i].frameURL = url
                scan.players[i].webView = web
                scan.players[i].frameInfo = nil
                // A blob lives in the frame's own document, which Kite's blob reader (main frame) can't reach here.
                scan.players[i].objectURL = nil
            }
            return scan
        }
        var sources: [VideoSource] = [], links: [VideoSource] = []
        var sniffedByFrame: [URL: [SniffedCandidate]] = [:]
        var allSniffed: [SniffedCandidate] = []
        var drmFrames = Set<URL>()
        var rejectedTarget = false

        func collectSniffed(_ capture: VideoSniffer.FrameCapture?, frame: WKFrameInfo?) {
            guard let capture else { return }
            let fURL = URL(string: capture.frameURL) ?? frame?.request.url ?? page
            if capture.drmDetected { drmFrames.insert(fURL) }
            var batch: [SniffedCandidate] = []
            for s in capture.streams {
                guard let url = URL(string: s.url) else { continue }
                guard allowed(url, from: page) else {
                    rejectedTarget = true
                    continue
                }
                let candidate = SniffedCandidate(
                    url: url,
                    kind: s.kind,
                    manifest: s.manifest,
                    headers: s.headers,
                    frameURL: fURL,
                    contentLength: s.contentLength,
                    timestamp: s.timestamp,
                    isDRM: s.isDRM || capture.drmDetected,
                    isLive: s.isLive,
                    webView: web,
                    frameInfo: frame
                )
                batch.append(candidate)
            }
            if !batch.isEmpty {
                sniffedByFrame[fURL, default: []].append(contentsOf: batch)
                allSniffed.append(contentsOf: batch)
            }
        }

        func collect(_ batch: [VideoSource]) {
            for var source in batch {
                source.locations.removeAll { location in
                    guard !allowed(location.url, from: page) else { return false }
                    rejectedTarget = true
                    return true
                }
                if var fallbacks = source.fallbackLocations {
                    fallbacks.removeAll { location in
                        guard !allowed(location.url, from: page) else { return false }
                        rejectedTarget = true
                        return true
                    }
                    source.fallbackLocations = fallbacks.isEmpty ? nil : fallbacks
                }
                guard !source.locations.isEmpty || source.blob != nil || source.protected || source.live else { continue }
                if source.publishedLink == true {
                    if links.count < 64 { links.append(source) }
                } else if sources.count < 64 { sources.append(source) }
            }
        }

        async let sniff = VideoSniffer.read(from: web, frame: nil)
        let mainScan = try await read(frame: nil)
        let mainSniff = await sniff
        let pageTitle = cleanTitle(mainScan.pageTitle, host: page.host)
        collect(mainScan.players)
        collectSniffed(mainSniff, frame: nil)

        let subframes = await AgentFrames.subframes(web, limit: 48)   // after the main scan, which waits for frames that are starting
        for start in stride(from: 0, to: subframes.count, by: 4) where sources.count < 64 {
            try Task.checkCancellation()
            let batch = subframes[start..<min(start + 4, subframes.count)]
            let reads = batch.map { frame in
                Task { @MainActor in
                    async let capture = VideoSniffer.read(from: web, frame: frame.info)
                    let embedded = try? await read(frame: frame.info)
                    return (embedded, await capture)
                }
            }
            for (frame, task) in zip(batch, reads) {
                let (embedded, capture) = await task.value
                if let embedded { collect(embedded.players) }
                collectSniffed(capture, frame: frame.info)
            }
        }
        if let chromium = web as? ChromiumWebView, let tabId = chromium.page.tabId {
            // Chromium: the bridge extension lists the tab's frames (cross-site ones included).
            let frames = await ChromiumBridge.shared.subframes(tab: tabId, limit: 48)
            for frame in frames where sources.count < 64 {
                try Task.checkCancellation()
                async let capture = VideoSniffer.read(from: chromium, chromiumFrame: frame.id)
                if let embedded = try? await read(chromium: chromium, frameId: frame.id, url: frame.url) { collect(embedded.players) }
                collectSniffed(await capture, frame: nil)
            }
        }
        guard web.url == page else { throw VideoError("The page changed. Open Download video again.") }

        // Deduplicate sniffed candidates and collapse HLS media playlists that are
        // already referenced by a captured HLS master playlist.
        func collapseSniffed(_ raw: [SniffedCandidate]) -> [SniffedCandidate] {
            var byURL: [URL: SniffedCandidate] = [:]
            for c in raw {
                if let existing = byURL[c.url] {
                    if (c.manifest != nil && existing.manifest == nil) || c.priority > existing.priority {
                        byURL[c.url] = c
                    }
                } else {
                    byURL[c.url] = c
                }
            }
            var childURLs = Set<URL>()
            for c in byURL.values where c.kind == "hls-master" {
                guard let text = c.manifest else { continue }
                for line in text.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                    if let resolved = URL(string: trimmed, relativeTo: c.url)?.absoluteURL {
                        childURLs.insert(resolved)
                    }
                }
            }
            return byURL.values
                .filter { !($0.kind == "hls-media" && childURLs.contains($0.url)) }
                .sorted { a, b in
                    if a.priority != b.priority { return a.priority > b.priority }
                    if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
                    if a.contentLength != b.contentLength { return (a.contentLength ?? 0) > (b.contentLength ?? 0) }
                    return a.url.absoluteString < b.url.absoluteString
                }
        }

        let collapsedAllSniffed = collapseSniffed(allSniffed)

        // Distinguish real finite Blobs (e.g. MediaRecorder) from MediaSource MSE blobs
        // (Twitch, Dailymotion and other streaming players) in parallel right now so MSE streams
        // deduplicate cleanly and finite Blobs already know their exact byte size.
        for i in sources.indices where sources[i].blob != nil {
            if let blob = sources[i].blob {
                if let isFinite = try? await blob.available(), !isFinite, !blob.ownsURL {
                    sources[i].blob = nil
                    sources[i].objectURL = nil
                }
            }
        }

        let loadedFrames = Set(sources.filter { $0.embedPlaceholder != true }.compactMap(\.frameURL))
            .union(collapsedAllSniffed.map(\.frameURL)).union(drmFrames)
        sources.removeAll { $0.embedPlaceholder == true && $0.locations.first.map { loadedFrames.contains($0.url) } == true }

        // Attach frame-captured manifests/streams to documentOnly (MSE/unloaded) players
        // and mark DRM-protected frames accurately.
        for i in sources.indices {
            let fURL = sources[i].frameURL ?? page
            if drmFrames.contains(fURL), sources[i].documentOnly == true, sources[i].blob == nil {
                sources[i].protected = true
            }
            if sources[i].documentOnly == true && sources[i].blob == nil && sources[i].embedPlaceholder != true {
                let frameCandidates = collapseSniffed(sniffedByFrame[fURL] ?? [])
                if !frameCandidates.isEmpty {
                    sources[i].sniffedFallbacks = frameCandidates
                    if sources[i].title == nil || isGenericLabel(sources[i].title ?? "") {
                        sources[i].title = pageTitle
                    }
                }
            }
        }

        // Surface any captured HLS/DASH manifests that aren't already attached to a
        // player (e.g., player inside a nested/cross-origin frame without a visible
        // <video>, or an MSE player sharing a page with a background preview <video>).
        let attachedSniffedURLs = Set(sources.flatMap { ($0.sniffedFallbacks ?? []).map(\.url) } + sources.flatMap { $0.locations.map(\.url) })
        let hasFiniteBlobInFrame = Set(sources.compactMap { $0.blob != nil ? ($0.frameURL ?? page) : nil })
        let hasMasterOrDashInFrame = Set(collapsedAllSniffed.filter { $0.kind == "hls-master" || $0.kind == "dash" }.map(\.frameURL))
        for candidate in collapsedAllSniffed where !attachedSniffedURLs.contains(candidate.url) {
            let isMasterOrDash = candidate.kind == "hls-master" || candidate.kind == "dash"
            let isMediaManifest = candidate.kind == "hls-media"
            if candidate.kind == "audio" { continue }
            // Avoid surfacing raw fetch() blobs that already resolved to a finite WebVideoBlob in the same frame.
            if !isMasterOrDash && hasFiniteBlobInFrame.contains(candidate.frameURL) { continue }
            // If this frame already has a concrete <video> (direct MP4/M3U8 sources) or a master playlist,
            // don't clutter/outrank it with orphan single-rendition media playlists.
            if !isMasterOrDash && (hasMasterOrDashInFrame.contains(candidate.frameURL)
                || sources.contains(where: { $0.documentOnly != true && $0.frameURL == candidate.frameURL })) { continue }
            let sniffTitle = pageTitle ?? cleanTitle(candidate.url.deletingPathExtension().lastPathComponent, host: candidate.url.host) ?? "Video"
            let extra = VideoSource(
                title: sniffTitle,
                locations: [.init(url: candidate.url, height: nil)],
                fallbackLocations: nil,
                protected: candidate.isDRM,
                live: candidate.isLive,
                playing: isMasterOrDash || isMediaManifest,
                publishedLink: false,
                documentOnly: false,
                objectURL: nil,
                ownsObjectURL: nil,
                objectHeight: nil,
                blob: nil,
                frameURL: candidate.frameURL,
                capturedKind: candidate.kind,
                inlineManifest: candidate.manifest,
                capturedHeaders: candidate.headers,
                sniffedFallbacks: nil,
                webView: candidate.webView,
                frameInfo: candidate.frameInfo
            )
            if sources.count < 64 { sources.append(extra) }
        }

        var pageSource = VideoSource(title: pageTitle, locations: [.init(url: page, height: nil)], protected: drmFrames.contains(page) && collapsedAllSniffed.allSatisfy(\.isDRM) && !collapsedAllSniffed.isEmpty,
                                     live: false, playing: false, documentOnly: true)
        pageSource.frameURL = page
        pageSource.webView = web
        if !collapsedAllSniffed.isEmpty {
            pageSource.sniffedFallbacks = collapsedAllSniffed
        }
        // A direct link that repeats a player's source (or another link) is
        // one choice. Keep the existing player first, including its DRM state.
        var mediaURLs = Set(sources.flatMap { $0.locations.map(\.url) })
        let uniqueLinks = links.filter { link in
            guard let url = link.locations.first?.url, allowed(url, from: page) else { return false }
            return mediaURLs.insert(url).inserted
        }
        let pageSite = page.host.map(BlockerBridge.site(for:))
        func publisherLink(_ source: VideoSource) -> Bool {
            guard let pageSite, let host = source.locations.first?.url.host else { return false }
            return BlockerBridge.site(for: host) == pageSite
        }
        let distinctLinks = uniqueLinks.filter(publisherLink) + uniqueLinks.filter { !publisherLink($0) }
        // Avoid rescanning the entire document with a native helper when an
        // explicitly disallowed target was already removed from this page.
        if rejectedTarget {
            let usable = sources.filter { $0.protected || $0.live || $0.blob != nil || $0.documentOnly != true } + distinctLinks
            guard !usable.isEmpty else { throw VideoError("This page did not offer a permitted media address.") }
            return usable
        }
        if sources.isEmpty && !distinctLinks.isEmpty { return distinctLinks + [pageSource] }
        // Unloaded or MSE players on the same page collapse to one watch-page entry
        // (keeping any manifest fallback from the main player), plus distinct embed pages.
        if sources.allSatisfy({ $0.documentOnly == true && $0.blob == nil && !$0.protected && !$0.live }) {
            var root = pageSource
            let allFallbacks = sources.compactMap(\.fallbackLocations).flatMap { $0 }
            if !allFallbacks.isEmpty {
                var seenFallback = Set<URL>()
                root.fallbackLocations = allFallbacks.filter { seenFallback.insert($0.url).inserted }
            }
            let mergedSniffed = collapseSniffed((root.sniffedFallbacks ?? []) + sources.compactMap(\.sniffedFallbacks).flatMap { $0 })
            if !mergedSniffed.isEmpty {
                root.sniffedFallbacks = mergedSniffed
            }
            if root.title == nil {
                root.title = sources.compactMap(\.title).first { !$0.isEmpty && !isGenericLabel($0) }
            }
            // Keep each embed's own streams and title. A page-level extractor can
            // otherwise return a trailer under the episode player's name.
            let hasDeclaredPlayer = sources.contains { $0.embedPlaceholder == true }
            var documents = hasDeclaredPlayer ? [] : [root]
            var seen: Set<URL> = hasDeclaredPlayer ? [] : [page]
            for source in sources {
                guard let url = source.locations.first?.url, webURL(url), seen.insert(url).inserted else { continue }
                documents.append(source)
            }
            func priority(_ source: VideoSource) -> Int {
                if source.locations.first?.url != page && (source.playing || source.sniffedFallbacks?.isEmpty == false) { return 2 }
                return source.embedPlaceholder == true ? 1 : 0
            }
            return documents.sorted { priority($0) > priority($1) } + distinctLinks
        }
        // Deduplicate multiple documentOnly entries pointing at the same URL while keeping real players.
        var deduped: [VideoSource] = []
        var seenDocURLs = Set<URL>()
        func sourceRank(_ s: VideoSource) -> Int {
            let hasMasterOrDash = (s.capturedKind == "hls-master" || s.capturedKind == "dash")
                || (s.sniffedFallbacks?.contains { $0.kind == "hls-master" || $0.kind == "dash" } == true)
            let isDirectDOM = s.documentOnly != true && s.capturedKind == nil
            if hasMasterOrDash { return s.playing ? 8 : 7 }
            if s.playing && isDirectDOM && s.loadedAudio == true { return 6 }
            if s.embedPlaceholder == true { return 5 }
            if s.playing && isDirectDOM { return 4 }
            if isDirectDOM { return 3 }
            if s.playing { return 2 }
            if s.capturedKind == "hls-media" || (s.sniffedFallbacks?.isEmpty == false) { return 1 }
            return 0
        }
        let ordered = sources.enumerated().sorted { a, b in
            let ra = sourceRank(a.element), rb = sourceRank(b.element)
            return ra != rb ? ra > rb : a.offset < b.offset
        }.map(\.element)
        for var source in ordered {
            if source.documentOnly == true && source.blob == nil && !source.protected && !source.live,
               let url = source.locations.first?.url {
                guard seenDocURLs.insert(url).inserted else { continue }
                if source.title == nil && url == page { source.title = pageTitle }
            }
            deduped.append(source)
        }
        if deduped.contains(where: { $0.documentOnly == true && $0.locations.first?.url != page }),
           !deduped.contains(where: { $0.protected || $0.live || $0.embedPlaceholder == true || $0.locations.first?.url == page }) {
            return deduped + distinctLinks + [pageSource]
        }
        return deduped + distinctLinks
    }
}

struct VideoError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum VideoTracks: String, CaseIterable {
    case both = "Video and sound"
    case video = "Video only"
    case audio = "Sound only"
}

/// Metadata comes from yt-dlp. Each entry keeps its original extractor result
/// so a download uses exactly the chosen video, even on a multi-video page.
struct VideoAsset {
    struct StreamFormat {
        let formatID: String
        let ext: String
        let vcodec: String
        let acodec: String
        let hasVideo: Bool
        let hasAudio: Bool
        let height: Int?
        let abr: Double?
        let vbr: Double?
        let tbr: Double?
        let filesize: Int64?
        let filesizeApprox: Int64?
        let fps: Double?

        var isAudioOnly: Bool { !hasVideo && hasAudio }
        var isVideoOnly: Bool { hasVideo && !hasAudio }

        func estimatedBytes(duration: Double?) -> (bytes: Int64, exact: Bool)? {
            if let filesize, filesize > 0 { return (filesize, true) }
            if let filesizeApprox, filesizeApprox > 0 { return (filesizeApprox, false) }
            guard let duration, duration > 0 else { return nil }
            let rate = tbr ?? ((vbr ?? 0) + (abr ?? 0))
            guard rate > 0 else { return nil }
            return (VideoFormat.estimateBytes(rate * 1000.0 / 8.0 * duration), false)
        }
    }

    struct Variant {
        var blob: WebVideoBlob?
        var nativePlan: NativeMediaPlan? = nil
        let metadata: Data
        let height: Int?
        let heights: [Int]
        let audioRates: [Int]
        let hasVideo: Bool
        let hasAudio: Bool
        let duration: Double?
        let formats: [StreamFormat]

        func supports(_ tracks: VideoTracks) -> Bool {
            switch tracks {
            case .both: return hasVideo && hasAudio
            case .video: return hasVideo
            case .audio: return hasAudio
            }
        }

        func selectedStreams(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> (video: StreamFormat?, audio: StreamFormat?) {
            let videoPool = formats.filter { $0.hasVideo }
            let audioPool = formats.filter { $0.hasAudio }

            func bestVideo(from pool: [StreamFormat]) -> StreamFormat? {
                let matchingHeight = pool.filter { stream in
                    guard let quality else { return true }
                    if height == quality && heights == [quality] { return true }
                    return stream.height == quality
                }
                let candidates = matchingHeight.isEmpty ? pool : matchingHeight
                let preferred = candidates.filter { format.videoCodecCompatible($0.vcodec) }
                let chosen = preferred.isEmpty ? candidates : preferred
                return chosen.max { a, b in
                    let ah = a.height ?? 0, bh = b.height ?? 0
                    if ah != bh { return ah < bh }
                    let ar = a.vbr ?? a.tbr ?? 0, br = b.vbr ?? b.tbr ?? 0
                    if ar != br { return ar < br }
                    return (a.fps ?? 0) < (b.fps ?? 0)
                }
            }

            func bestAudio(from pool: [StreamFormat], rate: Int?) -> StreamFormat? {
                let audioOnly = pool.filter { $0.isAudioOnly }
                let source = audioOnly.isEmpty ? pool : audioOnly
                let matchingRate = source.filter { stream in
                    guard let rate else { return true }
                    guard let abr = stream.abr else { return false }
                    return abr >= Double(rate) - 0.5 && abr < Double(rate) + 0.5
                }
                let candidates = matchingRate.isEmpty ? source : matchingRate
                let preferred = candidates.filter { format.audioCodecCompatible($0.acodec) }
                let chosen = preferred.isEmpty ? candidates : preferred
                return chosen.max { ($0.abr ?? $0.tbr ?? 0) < ($1.abr ?? $1.tbr ?? 0) }
            }

            switch tracks {
            case .audio:
                return (nil, bestAudio(from: audioPool, rate: quality))
            case .video:
                return (bestVideo(from: videoPool), nil)
            case .both:
                let v = bestVideo(from: videoPool)
                if let v, v.hasAudio {
                    // Prefer separate best video+audio if higher quality exists (matches bv*+ba/b).
                    let separateV = bestVideo(from: videoPool.filter(\.isVideoOnly))
                    let separateA = bestAudio(from: audioPool.filter(\.isAudioOnly), rate: nil)
                    if let sv = separateV, let sa = separateA, (sv.height ?? 0) >= (v.height ?? 0) {
                        return (sv, sa)
                    }
                    return (v, nil)
                }
                return (v, bestAudio(from: audioPool, rate: nil))
            }
        }

        func formatSelector(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> String {
            let h = quality.map { height == $0 && heights == [$0] ? "" : "[height=\($0)]" } ?? ""
            let vf = format.preferredVideoFilter ?? ""
            let af = format.preferredAudioFilter ?? ""
            switch tracks {
            case .audio:
                let rate = quality.map { "[abr>=\(Double($0) - 0.5)][abr<\(Double($0) + 0.5)]" } ?? ""
                if !af.isEmpty {
                    return "ba\(rate)\(af)/ba\(rate)/b\(af)/b/b*"
                }
                return quality != nil ? "ba\(rate)/ba/b/b*" : "ba/b/b*"
            case .video:
                if !vf.isEmpty { return "bv*\(h)\(vf)/bv*\(h)" }
                return "bv*\(h)"
            case .both:
                var clauses: [String] = []
                if !vf.isEmpty && !af.isEmpty {
                    clauses.append("bv*\(h)\(vf)+ba\(af)")
                    clauses.append("b\(h)\(vf)\(af)")
                }
                if !vf.isEmpty {
                    clauses.append("bv*\(h)\(vf)+ba")
                    clauses.append("b\(h)\(vf)")
                }
                if !af.isEmpty {
                    clauses.append("bv*\(h)+ba\(af)")
                }
                clauses.append("bv*\(h)+ba")
                clauses.append("b\(h)")
                clauses.append("bv*\(h)")
                return clauses.joined(separator: "/")
            }
        }

        /// Estimated network download size (before any local ffmpeg transcode).
        @MainActor
        func downloadEstimateBytes(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> Int64 {
            if let blob, blob.size > 0 { return blob.size }
            let pair = selectedStreams(for: tracks, quality: quality, format: format)
            let vBytes = pair.video?.estimatedBytes(duration: duration)?.bytes ?? 0
            let aBytes = pair.audio?.estimatedBytes(duration: duration)?.bytes ?? 0
            return VideoFormat.addBytes(vBytes, aBytes)
        }

        /// Estimated saved output file size (accounting for format conversion).
        @MainActor
        func estimatedOutputSize(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> (bytes: Int64, exact: Bool)? {
            if let blob, blob.size > 0 {
                let exact = format == .automatic || format == .mkv
                return (blob.size, exact)
            }
            let pair = selectedStreams(for: tracks, quality: quality, format: format)
            let vEst = pair.video?.estimatedBytes(duration: duration)
            let aEst = pair.audio?.estimatedBytes(duration: duration)
            let videoCodec = pair.video?.vcodec ?? ""
            let audioCodec = pair.audio?.acodec ?? pair.video?.acodec ?? ""
            let targetHeight = pair.video?.height ?? quality ?? height
            let isMuxedSingle = pair.video != nil && pair.audio == nil && (pair.video?.hasAudio == true)
            if isMuxedSingle, tracks == .both {
                if !format.needsTranscode(tracks: .both, video: videoCodec, audio: audioCodec) {
                    return vEst
                }
            }
            guard let raw = format.estimatedOutputBytes(
                tracks: tracks,
                videoBytes: vEst?.bytes,
                audioBytes: aEst?.bytes,
                videoCodec: videoCodec,
                audioCodec: audioCodec,
                height: targetHeight,
                duration: duration
            ) else { return nil }
            let inputExact: Bool = {
                switch tracks {
                case .audio: return aEst?.exact ?? false
                case .video: return vEst?.exact ?? false
                case .both:
                    if isMuxedSingle { return vEst?.exact ?? false }
                    return (vEst?.exact ?? false) && (aEst?.exact ?? false)
                }
            }()
            return (raw.bytes, raw.exact && inputExact)
        }

        func predictedExtension(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> String {
            let pair = selectedStreams(for: tracks, quality: quality, format: format)
            let videoCodec = pair.video?.vcodec ?? ""
            let audioCodec = pair.audio?.acodec ?? pair.video?.acodec ?? ""
            return format.predictedExtension(tracks: tracks, video: videoCodec, audio: audioCodec)
        }
    }

    let title: String
    var variants: [Variant]

    func qualities(for tracks: VideoTracks) -> [Int] {
        let values = variants.filter { $0.supports(tracks) }.flatMap { tracks == .audio ? $0.audioRates : $0.heights }
        return Set(values).sorted(by: >)
    }

    func bestVariant(for tracks: VideoTracks, quality: Int?) -> Variant? {
        let available = variants.filter { $0.supports(tracks) }
        let candidates = available.filter { variant in
            guard let quality else { return true }
            return (tracks == .audio ? variant.audioRates : variant.heights).contains(quality)
        }
        return candidates.max { a, b in
            let lhs = tracks == .audio ? a.audioRates.max() : a.heights.max()
            let rhs = tracks == .audio ? b.audioRates.max() : b.heights.max()
            return (lhs ?? 0) < (rhs ?? 0)
        }
    }

    @MainActor
    func estimatedSize(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> (bytes: Int64, exact: Bool)? {
        bestVariant(for: tracks, quality: quality)?.estimatedOutputSize(for: tracks, quality: quality, format: format)
    }

    @MainActor
    func downloadEstimateBytes(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> Int64 {
        bestVariant(for: tracks, quality: quality)?.downloadEstimateBytes(for: tracks, quality: quality, format: format) ?? 0
    }

    func predictedExtension(for tracks: VideoTracks, quality: Int?, format: VideoFormat) -> String {
        bestVariant(for: tracks, quality: quality)?.predictedExtension(for: tracks, quality: quality, format: format)
            ?? (format == .automatic ? (tracks == .audio ? "m4a" : "mp4") : format.rawValue.lowercased())
    }

    static func read(_ entry: [String: Any], fallback: String?, height: Int?, page: URL) throws -> VideoAsset? {
        guard entry["is_live"] as? Bool != true, !["is_upcoming", "is_live", "post_live"].contains(entry["live_status"] as? String ?? "") else {
            throw VideoError("This video is live. Try again when a recording is available.")
        }
        guard (entry["_type"] as? String ?? "video") == "video" else { return nil }
        // A provider can flag the entire item or individual renditions.
        // Explicit uncertainty is also a reason to leave a rendition out.
        func flagged(_ value: Any?) -> Bool {
            guard let value, !(value is NSNull) else { return false }
            return value as? Bool != false
        }
        guard !flagged(entry["has_drm"]) else { throw VideoError("The site marked this video as copy protected.") }
        let all = entry["formats"] as? [[String: Any]] ?? [entry]
        let mediaExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "m4a", "mp3", "ogg", "oga", "ogv", "opus", "wav", "flac", "aac",
                                            "ts", "m2ts", "flv", "avi", "wmv", "asf", "mpg", "mpeg", "3gp", "3g2", "m3u8", "mpd", "mka", "weba", "ac3", "eac3"]
        let formats = all.filter { format in
            let proto = format["protocol"] as? String ?? ""
            guard let ext = format["ext"] as? String, mediaExtensions.contains(ext.lowercased()),
                  let text = format["url"] as? String, let url = URL(string: text), VideoSource.allowed(url, from: page) else { return false }
            func reference(_ text: String, base: URL) -> URL? {
                guard let target = URL(string: text, relativeTo: base)?.absoluteURL, VideoSource.allowed(target, from: page) else { return nil }
                return target
            }
            if let manifest = format["manifest_url"] as? String, reference(manifest, base: url) == nil { return false }
            let base: URL
            if let raw = format["fragment_base_url"] as? String {
                guard let target = reference(raw, base: url) else { return false }
                base = target
            } else { base = url }
            if let fragments = format["fragments"] as? [[String: Any]], !fragments.allSatisfy({ fragment in
                guard let raw = (fragment["url"] ?? fragment["path"]) as? String else { return false }
                return reference(raw, base: base) != nil
            }) { return false }
            return !flagged(format["has_drm"]) && ["http", "https", "m3u8_native", "http_dash_segments", "m3u8"].contains(proto)
                && format["vcodec"] as? String != "images"
        }
        guard !formats.isEmpty else { return nil }
        let video = formats.filter { $0["vcodec"] as? String != "none" }
        let audio = formats.filter { $0["acodec"] as? String != "none" }
        func positiveDouble(_ raw: Any?) -> Double? {
            guard let n = raw as? NSNumber else { return nil }
            let d = n.doubleValue
            return d.isFinite && d > 0 ? d : nil
        }
        func positiveInt(_ raw: Any?) -> Int? {
            guard let n = raw as? NSNumber else { return nil }
            let i = n.intValue
            return i > 0 ? i : nil
        }
        func positiveInt64(_ raw: Any?) -> Int64? {
            guard let n = raw as? NSNumber else { return nil }
            let i = n.int64Value
            return i > 0 ? i : nil
        }
        let heights = video.compactMap { positiveInt($0["height"]) }
        // Only offer audio bitrates for independently selectable audio tracks.
        let audioOnlyFormats = audio.filter { $0["vcodec"] as? String == "none" }
        let rates: [Int] = audioOnlyFormats.compactMap { format in
            guard let abr = positiveDouble(format["abr"]), abr >= 0.5 && abr < 1_000_000 else { return nil }
            return Int(abr.rounded())
        }
        let duration = positiveDouble(entry["duration"])
        let parsedFormats: [StreamFormat] = formats.map { f in
            let rawV = f["vcodec"] as? String
            let rawA = f["acodec"] as? String
            let hasV = rawV != "none"
            let hasA = rawA != "none"
            let vcodec = hasV ? VideoFormat.canonicalCodec(rawV) : ""
            let acodec = hasA ? VideoFormat.canonicalCodec(rawA) : ""
            let h = positiveInt(f["height"]) ?? height
            let abr = positiveDouble(f["abr"])
            let vbr = positiveDouble(f["vbr"])
            let tbr = positiveDouble(f["tbr"])
            let fs = positiveInt64(f["filesize"])
            let fsa = positiveInt64(f["filesize_approx"])
            let fps = positiveDouble(f["fps"])
            return StreamFormat(
                formatID: f["format_id"] as? String ?? "",
                ext: (f["ext"] as? String ?? "").lowercased(),
                vcodec: vcodec, acodec: acodec, hasVideo: hasV, hasAudio: hasA, height: h,
                abr: abr, vbr: vbr, tbr: tbr,
                filesize: fs, filesizeApprox: fsa, fps: fps
            )
        }
        var info = entry.filter { !$0.key.hasPrefix("__") }
        info["formats"] = formats
        for key in ["requested_downloads", "requested_formats", "entries", "filepath", "_filename"] { info.removeValue(forKey: key) }
        let data = try JSONSerialization.data(withJSONObject: info)
        let variant = Variant(
            metadata: data, height: height,
            heights: heights.isEmpty ? [height].compactMap { $0 } : heights,
            audioRates: rates, hasVideo: !video.isEmpty, hasAudio: !audio.isEmpty,
            duration: duration, formats: parsedFormats
        )
        let title = String((fallback ?? entry["title"] as? String ?? "Video").prefix(180))
        return VideoAsset(title: title.isEmpty ? "Video" : title, variants: [variant])
    }
}
