import Foundation
import WebKit

/// Passive document-start observer injected into every frame (main + subframes)
/// to capture non-DRM HLS/DASH manifests and progressive video streams loaded
/// via fetch(), XMLHttpRequest, or native HTMLMediaElement playback.
///
/// Stealth invariants (verified by MediaCompatSelfTest):
/// - Registers NO page-world WKScriptMessageHandler (no `window.webkit` exposure).
/// - Adds NO enumerable or non-enumerable properties to `window`.
/// - Preserves native `Function.prototype.toString` output and property descriptor.
/// - Strictly records DRM signals (`encrypted`, `webkitneedkey`, FairPlay/Widevine/
///   PlayReady manifest tags) so copy-protected streams are always refused.
@MainActor
enum VideoSniffer {
    struct CapturedStream: Decodable {
        let url: String
        let kind: String          // "hls-master", "hls-media", "dash", "video", "audio"
        let contentType: String?
        let manifest: String?
        let headers: [String: String]?
        let frameURL: String
        let frameOrigin: String
        let contentLength: Int64?
        let isDRM: Bool
        let isLive: Bool
        let timestamp: Double
    }

    struct FrameCapture: Decodable {
        let frameURL: String
        let frameOrigin: String
        let drmDetected: Bool
        let streams: [CapturedStream]
    }

    /// Random per-launch event name used to query the closure-private buffer
    /// synchronously from Swift via `callAsyncJavaScript(..., contentWorld: .page)`.
    private static let queryEvent: String = {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "kite_ms_" + bytes.map { String(format: "%02x", $0) }.joined()
    }()

    private static let controllers = NSHashTable<WKUserContentController>.weakObjects()

    static func install(on controller: WKUserContentController) {
        controllers.add(controller)
        if VideoDownloadPrefs.enabled { addScripts(to: controller) }
    }

    private static let preparationHandler = PreparationHandler()

    private static func addScripts(to controller: WKUserContentController) {
        controller.addUserScript(userScript)
        controller.addUserScript(signalScript)
        controller.add(preparationHandler, contentWorld: FeatureWorld.world, name: "kiteVideoReady")
    }

    static func setEnabled(_ active: Bool) {
        guard active != VideoDownloadPrefs.enabled else { return }
        UserDefaults.standard.set(active, forKey: VideoDownloadPrefs.enabledKey)
        for controller in controllers.allObjects {
            if active {
                addScripts(to: controller)
            } else {
                controller.removeScriptMessageHandler(forName: "kiteVideoReady", contentWorld: FeatureWorld.world)
                let others = controller.userScripts.filter { $0.source != userScript.source && $0.source != signalScript.source }
                controller.removeAllUserScripts()
                others.forEach(controller.addUserScript)
            }
        }
        // Document-start scripts only affect future navigations. Pause existing
        // observers in place, without reloading pages or losing forms and scroll.
        for window in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            for tab in window.model.allTabs {
                if !active { tab.resetVideoInspection() }
                guard let web = tab.webView, VideoSource.webURL(web.url) else { continue }
                update(web, frame: nil, active: active)
                Task {
                    for frame in await AgentFrames.subframes(web, limit: 48) {
                        guard VideoDownloadPrefs.enabled == active else { return }
                        update(web, frame: frame.info, active: active)
                    }
                }
            }
        }
        NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
    }

    private static func update(_ web: WKWebView, frame: WKFrameInfo?, active: Bool) {
        let source = active ? userScript.source
            : "window.dispatchEvent(new Event(\(jsonString(queryEvent + "_pause"))))"
        web.evaluateJavaScript(source, in: frame, in: .page, completionHandler: nil)
    }

    private static let signalScript: WKUserScript = {
        let signals = """
        (() => {
          if (!/^https?:$/.test(location.protocol)) return;
          let timer, last = -Infinity;
          function notify() {
            if (timer) return;
            timer = setTimeout(() => {
              timer = null;
              last = performance.now();
              webkit.messageHandlers.kiteVideoReady?.postMessage(null);
            }, Math.max(0, 1000 - (performance.now() - last)));
          }
          window.addEventListener(\(jsonString(queryEvent + "_ready")), notify);
          for (const event of ['loadedmetadata', 'playing']) {
            document.addEventListener(event, e => { if (e.isTrusted && e.target.tagName === 'VIDEO') notify(); }, true);
          }
          function checkDocument() {
            if (document.getElementsByTagName('video').length > 0) { notify(); return; }
            if (document.getElementsByTagName('iframe').length > 0 && document.querySelector('iframe[allowfullscreen][data-src], iframe[allowfullscreen][data-lazy-src]')) { notify(); return; }
            if (document.querySelector('meta[property="og:video"], a[type^="video/"]')) notify();
          }
          document.addEventListener('DOMContentLoaded', checkDocument, {once: true});
          document.addEventListener('visibilitychange', () => { if (!document.hidden) checkDocument(); });
        })();
        """
        return WKUserScript(source: signals, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: FeatureWorld.world)
    }()

    private final class PreparationHandler: NSObject, WKScriptMessageHandler, PageMessageReceiver {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            prepare(message.webView)
        }

        /// The same message from a Chromium tab (the bridge extension's isolated world).
        func receive(_ message: PageMessage) async throws -> Any? {
            prepare(message.webView)
            return nil
        }

        private func prepare(_ web: WKWebView?) {
            guard VideoDownloadPrefs.enabled, let web, let tab = Features.tab(for: web) else { return }
            tab.videoInspection.prewarm(tab: tab, mediaChanged: true)
        }
    }

    /// Read captured streams from one frame (main frame when `frame == nil`).
    static func read(from web: WKWebView, frame: WKFrameInfo?) async -> FrameCapture? {
        let script = """
        const d = { data: null };
        try { window.dispatchEvent(new CustomEvent(ev, { detail: d })); } catch {}
        return d.data ? JSON.stringify(d.data) : null;
        """
        guard let json = try? await web.callAsyncJavaScript(
            script, arguments: ["ev": queryEvent], in: frame, contentWorld: .page
        ) as? String else { return nil }
        return try? JSONDecoder().decode(FrameCapture.self, from: Data(json.utf8))
    }

    /// Read captured streams from a subframe of a Chromium tab (`frameId`: the bridge extension's frame id). The
    /// capture lives in the frame's main world; Kite's isolated world there asks for it with a reply event whose
    /// detail is a string (an object detail doesn't cross worlds in Chromium).
    static func read(from web: ChromiumWebView, chromiumFrame frameId: Int) async -> FrameCapture? {
        let script = """
        const reply = ev + '_r' + Math.random().toString(36).slice(2);
        let out = null;
        const take = e => { if (typeof e.detail === 'string') out = e.detail; };
        window.addEventListener(reply, take);
        try { window.dispatchEvent(new CustomEvent(ev, { detail: reply })); } catch {}
        window.removeEventListener(reply, take);
        return out;
        """
        guard let json = try? await web.callAsync(script, arguments: ["ev": queryEvent],
                                                  frame: .chromium(extensionFrameId: frameId, engineFrame: nil),
                                                  world: PageWorld(FeatureWorld.world)) as? String else { return nil }
        return try? JSONDecoder().decode(FrameCapture.self, from: Data(json.utf8))
    }

    /// Fetch a URL using the originating frame's live WebKit network stack
    /// (same TLS fingerprint, cookies, Origin, and Referer). Used only as a
    /// fallback when direct URLSession download is rejected by a server for a
    /// non-DRM, SSRF-validated media URL.
    nonisolated static let frameFetchLimit = 32 * 1024 * 1024

    /// `headers` (captured Authorization / tokens) must already be scoped to `url`'s origin
    /// by the caller; a request carrying them does not follow redirects. The body is read
    /// as a stream and dropped once it passes `maxBytes` (at most `frameFetchLimit`).
    static func fetchBytes(in web: WKWebView, frame: WKFrameInfo?, page: URL, url: URL, headers: [String: String] = [:], range: String? = nil,
                           maxBytes: Int = frameFetchLimit) async throws -> Data {
        try Task.checkCancellation()
        guard web.url == page else { throw VideoError("The page containing this video was closed or changed.") }
        guard VideoSource.allowed(url, from: page) else { throw VideoError("This media address is not permitted from this page.") }
        let script = #"""
        const extra = {};
        if (extraHeaders && typeof extraHeaders === 'object') {
          for (const [k, v] of Object.entries(extraHeaders)) {
            if (!/^(?:origin|referer|host|cookie|user-agent|range|sec-)/i.test(k)) extra[k] = v;
          }
        }
        const hasExtra = Object.keys(extra).length > 0;
        async function load(cred, withExtra) {
          const init = { method: 'GET', credentials: cred, mode: 'cors' };
          const hdrs = withExtra ? Object.assign({}, extra) : {};
          // Captured credentials must not follow a redirect to another origin.
          if (withExtra && hasExtra) init.redirect = 'error';
          if (rangeHeader) hdrs['Range'] = rangeHeader;
          if (Object.keys(hdrs).length) init.headers = hdrs;
          const abort = new AbortController();
          init.signal = abort.signal;
          const timer = setTimeout(() => abort.abort(), 120000);
          try {
            const r = await fetch(targetUrl, init);
            if (!r.ok) { abort.abort(); return { ok: false, status: r.status }; }
            if (Number(r.headers.get('content-length') || 0) > maxBytes || !r.body) { abort.abort(); return { ok: false, status: 413 }; }
            const reader = r.body.getReader();
            const parts = [];
            let total = 0;
            for (;;) {
              const { done, value } = await reader.read();
              if (done) break;
              total += value.byteLength;
              if (total > maxBytes) { abort.abort(); return { ok: false, status: 413 }; }
              for (let i = 0; i < value.length; i += 16384) {
                parts.push(String.fromCharCode(...value.subarray(i, i + 16384)));
              }
            }
            return { ok: true, b64: btoa(parts.join('')) };
          } finally { clearTimeout(timer); }
        }
        for (const [cred, withExtra] of [['include', true], ['omit', true]].concat(hasExtra ? [['include', false]] : [])) {
          try {
            const got = await load(cred, withExtra);
            if (got.ok) return got.b64;
          } catch {}
        }
        return '';
        """#
        let b64 = try await web.callAsyncJavaScript(
            script,
            arguments: ["targetUrl": url.absoluteString, "extraHeaders": headers, "rangeHeader": range ?? "",
                        "maxBytes": min(max(maxBytes, 0), frameFetchLimit)],
            in: frame,
            contentWorld: FeatureWorld.world
        ) as? String ?? ""
        guard !b64.isEmpty, let data = Data(base64Encoded: b64) else {
            throw VideoError("The browser frame could not fetch this media segment.")
        }
        return data
    }

    private static let userScript = WKUserScript(
        source: makeSource(eventName: queryEvent),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .page
    )

    private static func makeSource(eventName: String) -> String {
        return """
        (() => {
          'use strict';
          if (typeof window === 'undefined' || !/^https?:$/i.test(location.protocol)) return;
          const EV = \(jsonString(eventName));
          const resume = new Event(EV + '_resume', { cancelable: true });
          if (!window.dispatchEvent(resume)) return;
          let active = true;
          window.addEventListener(EV + '_resume', e => { e.preventDefault(); active = true; });
          window.addEventListener(EV + '_pause', () => { active = false; entries.clear(); sentHeaders.clear(); held.length = 0; });
          const MAX_ENTRIES = 48;
          const MAX_MANIFEST = 512 * 1024;
          const entries = new Map();
          let drmDetected = false;

          // Preserve native Function.prototype.toString without changing its descriptor.
          const apply = Reflect.apply;
          const define = Object.defineProperty;
          const FProto = Function.prototype;
          const prevToString = FProto.toString;
          const natives = new WeakMap();   // each of our functions -> the one it stands for
          const wmGet = WeakMap.prototype.get;
          const wmSet = WeakMap.prototype.set;
          const wrappedToString = {
            toString() {
              return apply(prevToString, apply(wmGet, natives, [this]) || this, []);
            }
          }.toString;
          apply(wmSet, natives, [wrappedToString, prevToString]);
          try {
            define(FProto, 'toString', { value: wrappedToString, writable: true, enumerable: false, configurable: true });
          } catch {}
          function mask(fn, orig) {
            try { apply(wmSet, natives, [fn, orig]); } catch {}
            return fn;
          }

          function absURL(raw) {
            if (typeof raw !== 'string' || !raw) return '';
            try {
              const u = new URL(raw, document.baseURI || location.href);
              return (u.protocol === 'https:' || u.protocol === 'http:') ? u.href : '';
            } catch { return ''; }
          }

          function isManifestURL(url) {
            return /\\.(?:m3u8|m3u|mpd)(?:$|[?#])|[?&](?:format|type|ext)=(?:m3u8|mpd|hls|dash)(?:&|$)/i.test(url);
          }

          function isDirectVideoURL(url) {
            return /\\.(?:mp4|m4v|mov|webm|mkv|ogv|flv|avi)(?:$|[?#])/i.test(url);
          }

          function isManifestCT(ct) {
            return /mpegurl|dash\\+xml/i.test(ct);
          }

          // A body read as a stream is the only one looked at through a copy (see `Response.prototype.body` below).
          function mayStreamManifest(url, ct) {
            if (isManifestCT(ct) || isManifestURL(url)) return true;
            if (/^(?:video|audio|font|multipart)\\/|text\\/css|javascript|ecmascript|event-stream|wasm|pdf|zip|protobuf|x-www-form-urlencoded/i.test(ct)) return false;
            if (/text\\/html/i.test(ct)) return /(?:m3u8|mpd|manifest|master|playlist|hls|dash|stream)/i.test(url);
            return !/\\.(?:ts|m4s|m4f|cmfv|cmfa|vtt|srt|ttml|svg|ico|woff2?|ttf|otf|css|js|mjs|cjs|map|wasm|pdf|zip|gz|mp4|webm|mkv)(?:$|[?#])/i.test(url);
          }

          // Whether a body starts as a manifest does. Nearly every body is something else and is done after a character.
          function startsAsManifest(text) {
            let i = 0, c = text.charCodeAt(0);
            while ((c <= 32 || c === 0xFEFF) && i < 1024) c = text.charCodeAt(++i);
            if (c === 35) return text.startsWith('#EXTM3U', i);
            return c === 60 && /^<\\?xml|<MPD\\b/i.test(text.slice(i, i + 2048));
          }

          // The text of a manifest in these bytes, or null.
          function manifestIn(bytes) {
            if (bytes.length < 7 || bytes.length > MAX_MANIFEST) return null;
            let i = bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF ? 3 : 0;
            while (bytes[i] <= 32 && i < 1024) i++;
            if (bytes[i] !== 35 && bytes[i] !== 60) return null;
            if (!startsAsManifest(new TextDecoder().decode(bytes.subarray(i, i + 2048)))) return null;
            return new TextDecoder().decode(bytes);
          }

          function detectManifestDRM(text, kind) {
            if (kind === 'dash') {
              if (/<ContentProtection\\b/i.test(text)) {
                if (/edef8ba9-79d6-4ace-a3c8-27dcd51d21ed|9a04f079-9840-4286-ab92-e65be0885f95|94ce86fb-07ff-4f43-adb8-93d2fa968ca2|mp4protection|cenc|cbcs|fairplay|widevine|playready/i.test(text)) {
                  return true;
                }
              }
              return false;
            }
            // HLS: FairPlay / Widevine / PlayReady / SAMPLE-AES DRM vs clear RFC 8216 AES-128.
            const keyLines = text.match(/^#EXT-X-(?:SESSION-)?KEY:.*$/gm) || [];
            for (const line of keyLines) {
              if (/METHOD=SAMPLE-AES|KEYFORMAT=.*(?:streamingkeydelivery|edef8ba9|playready|widevine|fairplay)|URI=["']?skd:\\/\\//i.test(line)) {
                return true;
              }
            }
            return false;
          }

          function classifyManifestText(text) {
            if (!text || typeof text !== 'string') return null;
            const head = text.replace(/^\\uFEFF/, '').trimStart();
            if (head.startsWith('#EXTM3U')) {
              if (/^#EXT-X-I-FRAMES-ONLY\\b/m.test(head) || /^#EXT-X-IMAGES-ONLY\\b/m.test(head)) return null;
              const isMaster = /^#EXT-X-STREAM-INF:/m.test(head);
              const hasSegments = /^#EXTINF:/m.test(head) || /^#EXT-X-TARGETDURATION:/m.test(head);
              if (!isMaster && !hasSegments) return null;
              if (!isMaster) {
                // Skip WebVTT / subtitle / caption HLS playlists (keep image extensions allowed since some CDNs disguise TS segments as .png/.jpg).
                const segLines = head.split(/\\r?\\n/).map(l => l.trim()).filter(l => l && !l.startsWith('#')).slice(0, 8);
                if (segLines.length && segLines.every(l => /\\.(?:vtt|webvtt|srt|ttml|dfxp|scc)(?:$|[?#])/i.test(l))) return null;
                if (segLines.length && segLines.every(l => /\\.(?:aac|m4a|mp3|ogg|oga|opus|ac3|ec3|eac3|wav|flac)(?:$|[?#])/i.test(l))) {
                  const isLive = !/^#EXT-X-ENDLIST\\b/m.test(head) && !/^#EXT-X-PLAYLIST-TYPE:\\s*VOD\\b/mi.test(head);
                  return { kind: 'audio', isLive, isDRM: detectManifestDRM(head, 'hls') };
                }
              }
              const isLive = !isMaster && hasSegments && !/^#EXT-X-ENDLIST\\b/m.test(head) && !/^#EXT-X-PLAYLIST-TYPE:\\s*VOD\\b/mi.test(head);
              const isDRM = detectManifestDRM(head, 'hls');
              return { kind: isMaster ? 'hls-master' : 'hls-media', isLive, isDRM };
            }
            if (/^(?:<\\?xml[^>]*>\\s*)?(?:<!--[\\s\\S]*?-->\\s*)*<MPD\\b/i.test(head.slice(0, 1024)) || /<MPD\\b[^>]*xmlns/i.test(head.slice(0, 2048))) {
              const isLive = /\\btype\\s*=\\s*["']dynamic["']/i.test(head.slice(0, 2048));
              const isDRM = detectManifestDRM(head, 'dash');
              return { kind: 'dash', isLive, isDRM };
            }
            return null;
          }

          function parseTotalLength(lenHeader, rangeHeader) {
            if (rangeHeader) {
              const m = /\\/(\\d+)$/.exec(rangeHeader.trim());
              if (m) { const n = Number(m[1]); if (n > 0) return n; }
            }
            if (lenHeader) {
              const n = Number(lenHeader);
              if (n > 0) return n;
            }
            return null;
          }

          function record(item) {
            if (!active || !item || !item.url || !/^https?:\\/\\//i.test(item.url)) return;
            if (item.isDRM) drmDetected = true;
            const prev = entries.get(item.url);
            const merged = {
              url: item.url,
              kind: item.kind || prev?.kind || 'video',
              contentType: item.contentType || prev?.contentType || null,
              manifest: (item.manifest && item.manifest.length <= MAX_MANIFEST) ? item.manifest : (prev?.manifest || null),
              headers: (item.headers && Object.keys(item.headers).length) ? item.headers : (prev?.headers || null),
              frameURL: location.href,
              frameOrigin: location.origin,
              contentLength: item.contentLength || prev?.contentLength || null,
              isDRM: !!(item.isDRM || prev?.isDRM),
              isLive: !!item.isLive,
              timestamp: Date.now()
            };
            entries.delete(item.url);
            entries.set(item.url, merged);
            if (merged.kind !== 'audio' && (!prev || prev.kind !== merged.kind || !prev.manifest && merged.manifest) &&
                (merged.kind === 'hls-master' || merged.kind === 'dash' || !prev && entries.size === 1)) {
              window.dispatchEvent(new Event(EV + '_ready'));
            }
            while (entries.size > MAX_ENTRIES) {
              const oldest = entries.keys().next().value;
              entries.delete(oldest);
            }
          }

          function sanitizeHeaders(raw) {
            const out = {};
            if (!raw) return null;
            let count = 0;
            const add = (k, v) => {
              if (count >= 8 || typeof k !== 'string' || typeof v !== 'string') return;
              const lk = k.trim().toLowerCase();
              if (!lk || lk === 'range' || lk === 'if-none-match' || lk === 'if-modified-since' || lk === 'cookie') return;
              if (v.length > 512) return;
              out[k.trim()] = v;
              count++;
            };
            if (raw instanceof Headers) {
              raw.forEach((v, k) => add(k, v));
            } else if (Array.isArray(raw)) {
              for (const pair of raw) if (Array.isArray(pair) && pair.length >= 2) add(pair[0], pair[1]);
            } else if (typeof raw === 'object') {
              for (const [k, v] of Object.entries(raw)) add(k, String(v));
            }
            return count ? out : null;
          }

          function inspectResponseText(url, ct, text, headers) {
            const info = classifyManifestText(text);
            if (!info) return false;
            record({ url, kind: info.kind, contentType: ct || null, manifest: text, headers, isDRM: info.isDRM, isLive: info.isLive });
            return true;
          }

          const typeOf = header => (header || '').split(';')[0].trim().toLowerCase();

          // A copy of the body, read beside the page: stops at the first bytes unless they start a manifest.
          async function inspectCopy(resp, url, ct) {
            const totalLen = parseTotalLength(resp.headers.get('content-length'), resp.headers.get('content-range'));
            if (totalLen && totalLen > MAX_MANIFEST) return;
            let reader;
            try { reader = apply(responseBody, apply(responseClone, resp, []), [])?.getReader(); } catch {}
            if (!reader) return;
            const decoder = new TextDecoder();
            let acc = '';
            let bytes = 0;
            let checked = false;
            try {
              for (;;) {
                const { done, value } = await reader.read();
                if (done) break;
                if (value) { bytes += value.byteLength; acc += decoder.decode(value, { stream: true }); }
                // Over the limit: stop reading, or the cloned branch keeps buffering while the page plays.
                if (bytes > MAX_MANIFEST) { reader.cancel().catch(() => {}); return; }
                if (!checked && acc.length >= 16) {
                  checked = true;
                  if (!startsAsManifest(acc)) { reader.cancel().catch(() => {}); return; }
                }
              }
              acc += decoder.decode();
              inspectResponseText(url, ct, acc, sentHeaders.get(url));
            } catch {
              try { reader.cancel().catch(() => {}); } catch {}
            }
          }

          // 1. Observe fetch(), and the bodies where the page itself reads them.
          //
          // A manifest can come with any type (application/json, image/jpeg, …) from an address that tells nothing,
          // so the first character of every body counts. Copying each response to see it (`clone()`) made
          // fetch-heavy pages 15 to 18 % more expensive; here the page's own result is looked at on its way.
          const promiseThen = Promise.prototype.then;
          const RProto = window.Response && Response.prototype;
          const bodyProperty = RProto && Object.getOwnPropertyDescriptor(RProto, 'body');
          const responseBody = bodyProperty && bodyProperty.get, responseClone = RProto && RProto.clone;
          const sentHeaders = new Map();
          const held = [];      // [address, type, WeakRef] of the blobs of image responses, read once a video starts
          let videoSeen = false;

          const complete = resp => (resp.status === 200 || resp.status === 206) && /^https?:/.test(resp.url);
          function inspectBody(resp, text) {
            if (complete(resp)) inspectManifest(resp.url, typeOf(resp.headers.get('content-type')), text);
          }
          function inspectManifest(url, ct, text) {
            if (entries.get(url)?.manifest !== text) inspectResponseText(url, ct, text, sentHeaders.get(url));
          }
          async function inspectBlob(url, ct, blob) {
            try {
              const text = manifestIn(new Uint8Array(await blob.slice(0, 2048).arrayBuffer()));
              if (text) inspectManifest(url, ct, blob.size > 2048 ? await blob.text() : text);
            } catch {}
          }
          const readers = {
            text(resp, text) { if (text.length <= MAX_MANIFEST && startsAsManifest(text)) inspectBody(resp, text); },
            arrayBuffer(resp, buffer) { const text = manifestIn(new Uint8Array(buffer)); if (text) inspectBody(resp, text); },
            bytes(resp, bytes) { const text = manifestIn(bytes); if (text) inspectBody(resp, text); },
            blob(resp, blob) {
              const url = resp.url, ct = blob.type;
              if (blob.size < 7 || blob.size > MAX_MANIFEST || !complete(resp) || !mayStreamManifest(url, ct)) return;
              // Reading a blob goes through another process, and pages load pictures this way all the time. A
              // manifest only matters with a player, so those wait for one.
              if (!/^image\\//.test(ct) || videoSeen || document.getElementsByTagName('video').length) { inspectBlob(url, ct, blob); return; }
              held.push([url, ct, new WeakRef(blob)]);
              if (held.length > MAX_ENTRIES) held.shift();
            },
          };
          function playerAppeared() {
            videoSeen = true;
            for (const [url, ct, ref] of held.splice(0)) {
              const blob = ref.deref();
              if (blob) inspectBlob(url, ct, blob);
            }
          }
          let watching = false;
          function watchBodies() {   // at the frame's first fetch: most frames never do
            watching = true;
            if (!responseBody || typeof responseClone !== 'function') return;
            for (const name of Object.keys(readers)) {
              const orig = RProto[name], look = readers[name];
              if (typeof orig !== 'function') continue;
              const hooked = { [name]() {
                const promise = apply(orig, this, arguments);
                return active ? apply(promiseThen, promise, [value => { try { look(this, value); } catch {} return value; }]) : promise;
              } }[name];
              try { define(RProto, name, { value: mask(hooked, orig), writable: true, enumerable: true, configurable: true }); } catch {}
            }
            // Read as a stream (or only asked for): nothing to look at later, so this one is copied.
            const streamed = new WeakSet();
            const hookedBody = Object.getOwnPropertyDescriptor({ get body() {
              try {
                if (active && !streamed.has(this) && !this.bodyUsed && complete(this)) {
                  streamed.add(this);
                  const ct = typeOf(this.headers.get('content-type'));
                  if (!isManifestCT(ct) && !isManifestURL(this.url) && mayStreamManifest(this.url, ct)) inspectCopy(this, this.url, ct);
                }
              } catch {}
              return apply(responseBody, this, []);
            } }, 'body').get;
            try { define(RProto, 'body', { get: mask(hookedBody, responseBody), set: undefined, enumerable: true, configurable: true }); } catch {}
          }
          const origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            const hookedFetch = function fetch(input, init) {
              if (!active) return apply(origFetch, this, arguments);
              if (!watching) watchBodies();
              let reqUrl = '';
              let reqMethod = 'GET';
              let reqHeaders = null;
              try {
                if (typeof input === 'string') reqUrl = input;
                else if (input instanceof URL) reqUrl = input.href;
                else if (input && typeof input.url === 'string') {
                  reqUrl = input.url;
                  reqMethod = (input.method || 'GET').toUpperCase();
                  if (input.headers) reqHeaders = sanitizeHeaders(input.headers);
                }
                if (init) {
                  if (init.method) reqMethod = String(init.method).toUpperCase();
                  if (init.headers) reqHeaders = sanitizeHeaders(init.headers) || reqHeaders;
                }
              } catch {}
              const promise = apply(origFetch, this, arguments);
              if (reqMethod === 'GET' || reqMethod === 'HEAD') {
                apply(promiseThen, promise, [resp => {
                  try {
                    if (!active || !resp || (resp.status !== 200 && resp.status !== 206)) return;
                    const finalUrl = /^https?:/.test(resp.url) ? resp.url : absURL(reqUrl);
                    if (!finalUrl) return;
                    const ct = typeOf(resp.headers.get('content-type'));
                    if (/^video\\//.test(ct) && ct !== 'video/mp2t' || isDirectVideoURL(finalUrl) && !/text\\/html|json/.test(ct)) {
                      const totalLen = parseTotalLength(resp.headers.get('content-length'), resp.headers.get('content-range'));
                      if (!totalLen || totalLen >= 131072) {
                        record({ url: finalUrl, kind: 'video', contentType: ct, headers: reqHeaders, contentLength: totalLen });
                        return;
                      }
                    }
                    // What was sent, for a manifest in the body (Response.prototype below).
                    if (reqHeaders) {
                      sentHeaders.delete(finalUrl);
                      sentHeaders.set(finalUrl, reqHeaders);
                      if (sentHeaders.size > MAX_ENTRIES) sentHeaders.delete(sentHeaders.keys().next().value);
                    }
                    if (isManifestCT(ct) || isManifestURL(finalUrl)) inspectCopy(resp, finalUrl, ct);
                  } catch {}
                }, () => {}]);
              }
              return promise;
            };
            try { define(window, 'fetch', { value: mask(hookedFetch, origFetch), writable: true, enumerable: true, configurable: true }); } catch {}
          }

          // 2. Observe XMLHttpRequest
          const XHR = window.XMLHttpRequest;
          if (XHR && XHR.prototype) {
            const xhrMeta = new WeakMap();
            const origOpen = XHR.prototype.open;
            const origSetHeader = XHR.prototype.setRequestHeader;
            const origSend = XHR.prototype.send;

            XHR.prototype.open = mask(function open(method, url) {
              if (!active) return apply(origOpen, this, arguments);
              try {
                xhrMeta.set(this, { method: String(method || 'GET').toUpperCase(), url: absURL(String(url || '')), headers: {} });
              } catch {}
              return apply(origOpen, this, arguments);
            }, origOpen);

            XHR.prototype.setRequestHeader = mask(function setRequestHeader(k, v) {
              if (!active) return apply(origSetHeader, this, arguments);
              try {
                const m = xhrMeta.get(this);
                if (m && typeof k === 'string' && typeof v === 'string') m.headers[k] = v;
              } catch {}
              return apply(origSetHeader, this, arguments);
            }, origSetHeader);

            XHR.prototype.send = mask(function send() {
              if (!active) return apply(origSend, this, arguments);
              try {
                const m = xhrMeta.get(this);
                if (m && (m.method === 'GET' || m.method === 'HEAD') && !m.hooked) {
                  m.hooked = true;
                  this.addEventListener('load', () => {
                    try {
                      if (!active || this.status !== 200 && this.status !== 206) return;
                      const finalUrl = absURL(this.responseURL || m.url);
                      if (!finalUrl) return;
                      const ct = typeOf(this.getResponseHeader('content-type'));
                      if (/^video\\//.test(ct) && ct !== 'video/mp2t' || isDirectVideoURL(finalUrl) && !/text\\/html|json/.test(ct)) {
                        const totalLen = parseTotalLength(this.getResponseHeader('content-length'), this.getResponseHeader('content-range'));
                        if (!totalLen || totalLen >= 131072) {
                          record({ url: finalUrl, kind: 'video', contentType: ct, headers: sanitizeHeaders(m.headers), contentLength: totalLen });
                          return;
                        }
                      }
                      let txt = null;
                      if (this.responseType === '' || this.responseType === 'text') {
                        txt = this.responseText;
                        if (txt.length > MAX_MANIFEST || !startsAsManifest(txt)) return;
                      } else if (this.responseType === 'arraybuffer' && this.response instanceof ArrayBuffer) {
                        txt = manifestIn(new Uint8Array(this.response));
                      }
                      if (txt) inspectResponseText(finalUrl, ct, txt, sanitizeHeaders(m.headers));
                    } catch {}
                  }, { passive: true });
                }
              } catch {}
              return apply(origSend, this, arguments);
            }, origSend);
          }

          // 3. Observe URL.createObjectURL(Blob) for JS-constructed HLS/DASH playlists
          if (typeof URL !== 'undefined' && typeof URL.createObjectURL === 'function') {
            const origCreateObj = URL.createObjectURL;
            const hookedCreateObj = function createObjectURL(obj) {
              if (!active) return apply(origCreateObj, this, arguments);
              const out = apply(origCreateObj, this, arguments);
              if (held.length && !(obj instanceof Blob)) playerAppeared();   // a MediaSource
              try {
                if (obj instanceof Blob && obj.size >= 16 && obj.size <= MAX_MANIFEST) {
                  const t = (obj.type || '').toLowerCase();
                  if (!t || /mpegurl|dash\\+xml|text\\/plain|octet-stream|xml/.test(t)) {
                    obj.text().then(txt => {
                      const info = classifyManifestText(txt);
                      if (!info) return;
                      if (info.isDRM) { drmDetected = true; return; }
                      const matches = txt.match(/https?:\\/\\/[^\\s"'<>]+/g) || [];
                      for (const raw of matches.slice(0, 8)) {
                        const u = absURL(raw);
                        if (!u) continue;
                        if (isManifestURL(u) || info.kind === 'hls-master') {
                          record({ url: u, kind: info.kind === 'dash' ? 'dash' : 'hls-media', isDRM: info.isDRM, isLive: info.isLive });
                        }
                      }
                    }).catch(() => {});
                  }
                }
              } catch {}
              return out;
            };
            try { define(URL, 'createObjectURL', { value: mask(hookedCreateObj, origCreateObj), writable: true, enumerable: true, configurable: true }); } catch {}
          }

          // 4. Observe native HTMLMediaElement playback & DRM events
          function inspectMediaEl(el) {
            if (!active || !el || el.tagName !== 'VIDEO') return;
            if (el.mediaKeys || el.webkitKeys) { drmDetected = true; return; }
            const src = absURL(el.currentSrc || el.src || '');
            if (!src) return;
            if (isManifestURL(src)) {
              const kind = /\\.mpd(?:$|[?#])|[?&](?:format|type)=mpd/i.test(src) ? 'dash' : 'hls-master';
              record({ url: src, kind, isLive: el.duration === Infinity });
            } else if (isDirectVideoURL(src)) {
              record({ url: src, kind: 'video', isLive: el.duration === Infinity });
            }
          }
          document.addEventListener('encrypted', () => { drmDetected = true; }, true);
          document.addEventListener('webkitneedkey', () => { drmDetected = true; }, true);
          for (const ev of ['loadstart', 'loadedmetadata', 'play']) {
            document.addEventListener(ev, e => { try { if (held.length && e.target.tagName === 'VIDEO') playerAppeared(); inspectMediaEl(e.target); } catch {} }, true);
          }

          // Native media requests and preload links can bypass both fetch and XHR.
          // Resource Timing supplies their URL; the native parser validates the playlist.
          if (typeof PerformanceObserver === 'function') {
            try {
              new PerformanceObserver(list => {
                if (!active) return;
                for (const entry of list.getEntries()) {
                  const url = entry.name;
                  if (!isManifestURL(url) || entries.has(url)) continue;
                  const dash = /\\.mpd(?:$|[?#])|[?&](?:format|type|ext)=(?:dash|mpd)(?:&|$)/i.test(url);
                  const master = /(?:master|multivariant)[^/]*\\.m3u8(?:$|[?#])/i.test(url);
                  record({url, kind: dash ? 'dash' : master ? 'hls-master' : 'hls-media'});
                }
              }).observe({type: 'resource', buffered: true});
            } catch {}
          }

          // 4. Synchronous read-only snapshot listener (random per-launch event name)
          window.addEventListener(EV, e => {
            if (!e || !e.detail) return;
            // A string detail names the event to answer with (from another world: Chromium's isolated world).
            const replyTo = typeof e.detail === 'string' && e.detail.startsWith(EV + '_r') ? e.detail : null;
            if (!replyTo && typeof e.detail !== 'object') return;
            if (held.length) playerAppeared();
            const data = {
              frameURL: location.href,
              frameOrigin: location.origin,
              drmDetected,
              streams: Array.from(entries.values()).filter(item => item.frameURL.split('#')[0] === location.href.split('#')[0])
            };
            if (replyTo) { try { window.dispatchEvent(new CustomEvent(replyTo, { detail: JSON.stringify(data) })); } catch {} }
            else e.detail.data = data;
          });
        })();
        """
    }

    private static func jsonString(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text), let encoded = String(data: data, encoding: .utf8) else { return "\"\"" }
        return encoded
    }
}
