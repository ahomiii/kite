import AppKit
import WebKit

/// Streaming parity with Safari. Netflix, Disney+, Prime Video, Apple TV+, Max,
/// YouTube, Twitch and Spotify pick their player, DRM and top quality from what
/// the browser says it is and what it can do. A WKWebView already has Safari's
/// whole media stack with the default preferences (FairPlay `com.apple.fps`
/// through modern and legacy EME, MSE and ManagedMediaSource, HEVC / Dolby Vision /
/// HDR10 / HLG, E-AC-3 + Atmos, Media Capabilities, picture in picture, AirPlay,
/// Media Session): `Tests/MediaProbe/probe.html` checks ~280 of these and finds them
/// identical in Kite and Safari (docs/streaming.md). What differed is identity,
/// which this file makes Safari's:
///
/// - the user agent's `Version/…` is the installed Safari's, exactly (27.0.1, not 27.0);
/// - `window.safari.pushNotification`, a Safari-only object the classic
///   "is this Safari?" checks look for, with Safari's exact shape;
/// - no `window.webkit` on web pages (Safari has none; WebKit adds it to every page of
///   an app with a page-world message handler, a well-known "in-app web view" tell):
///   Kite's page-world `kite` handler is only attached while a tab shows a kite:// page.
///
/// Costs: one plist read at the first web view, one ~1 KB document-start script per
/// frame, nothing while idle.
@MainActor
enum MediaCompat {
    // MARK: User agent

    /// The installed Safari's version ("27.0.1"), which Safari puts in its user agent.
    /// Read from Safari's Info.plist (WebKit is updated together with Safari, so the
    /// two always match); macOS's version when Safari isn't there.
    nonisolated static let safariVersion: String = {
        for path in ["/Applications/Safari.app", "/System/Cryptexes/App/System/Applications/Safari.app"] {
            if let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist"),
               let version = info["CFBundleShortVersionString"] as? String, isVersion(version) { return version }
        }
        // Safari 26+ follows macOS's version; Safari 17/18 shipped with macOS 14/15.
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let major = os.majorVersion >= 26 ? os.majorVersion : os.majorVersion + 3
        return os.patchVersion > 0 ? "\(major).\(os.minorVersion).\(os.patchVersion)" : "\(major).\(os.minorVersion)"
    }()

    nonisolated static func isVersion(_ text: String) -> Bool {
        text.range(of: #"^\d{2,3}(\.\d{1,3}){1,2}$"#, options: .regularExpression) != nil
    }

    /// Appended by WebKit to "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)
    /// AppleWebKit/605.1.15 (KHTML, like Gecko)": Safari's user agent, byte for byte.
    nonisolated static let applicationName = "Version/\(safariVersion) Safari/605.1.15"

    // MARK: Page scripts

    /// WebEngine.configureFresh: every tab's user content controller.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(safariScript)
    }

    private static let safariScript = WKUserScript(source: safariSource, injectionTime: .atDocumentStart,
                                                   forMainFrameOnly: false, in: .page)

    /// `window.safari = { pushNotification }` as Safari defines it (property flags,
    /// prototype, native-looking functions, "[object SafariRemoteNotification]").
    /// Legacy Safari push isn't supported: permission is "default", requests are denied.
    static let safariSource = """
    (() => {
      'use strict';
      if (Object.prototype.hasOwnProperty.call(window, 'safari')) return;
      const apply = Reflect.apply, define = Object.defineProperty, later = setTimeout;
      const P = Function.prototype, real = P.toString, names = new WeakMap(), get = WeakMap.prototype.get, put = WeakMap.prototype.set;
      // Our functions print as native code, like Safari's own.
      const toString = { toString() { const s = apply(get, names, [this]); return s === undefined ? apply(real, this, []) : s; } }.toString;
      apply(put, names, [toString, apply(real, real, [])]);
      define(P, 'toString', { value: toString, writable: true, enumerable: false, configurable: true });
      const native = (name, impl) => {
        const f = { [name](...args) { return apply(impl, this, args); } }[name];
        define(f, 'length', { value: 0 });
        apply(put, names, [f, 'function ' + name + '() {\\n    [native code]\\n}']);
        return f;
      };
      const answer = permission => ({ deviceToken: null, permission });
      const proto = {};
      Object.defineProperties(proto, {
        permission: { value: native('permission', function (id) {
          if (id === undefined) throw new Error('Invalid website push ID');
          return answer('default');
        }), configurable: true },
        requestPermission: { value: native('requestPermission', function (url, id, info, callback) {
          if (typeof callback === 'function') later(() => callback(answer('denied')), 0);
        }), configurable: true },
        [Symbol.toStringTag]: { value: 'SafariRemoteNotification', configurable: true },
      });
      const safari = {};
      define(safari, 'pushNotification', { value: Object.create(proto), enumerable: true });
      define(window, 'safari', { value: safari, writable: true, enumerable: true, configurable: true });
    })();
    """

    // MARK: window.webkit

    /// The page-world handler InternalPages.register(on:) adds for kite:// pages.
    static let bridgeName = "kite"

    /// Controllers whose page-world `kite` handler is detached (their tab shows a web page).
    private static let detached = NSHashTable<WKUserContentController>.weakObjects()

    /// TabWebDelegate, before a main-frame navigation: the page-world `kite` handler
    /// (kite:// pages' bridge, InternalPages) exists only while the tab shows a kite://
    /// page, so web pages get no `window.webkit` (WebKit decides when a document's
    /// window is created). kite:// pages only load through this policy check.
    static func prepareMainFrame(url: URL, in controller: WKUserContentController) {
        let isInternal = url.scheme?.lowercased() == InternalPages.scheme
        if isInternal, detached.contains(controller) {
            detached.remove(controller)
            controller.addScriptMessageHandler(InternalPages.shared, contentWorld: .page, name: bridgeName)
        } else if !isInternal, !detached.contains(controller) {
            controller.removeScriptMessageHandler(forName: bridgeName, contentWorld: .page)
            detached.add(controller)
        }
    }
}

#if DEBUG
/// `Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteMediaSelfTest YES`
/// [-KiteMediaBaseline <safari.json from scripts/media-probe.sh>]
/// Runs Tests/MediaProbe/probe.html (offline, secure https origin) in a real tab and
/// checks what streaming sites need for top quality, Safari identity, the
/// window.webkit handling, and that in-window fullscreen keeps media playing. With a
/// baseline, every probe key must also equal Safari's. Prints
/// "MEDIA SELFTEST: n passed, m failed" and quits.
@MainActor
enum MediaCompatSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteMediaSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
            print("  FAIL timed out\nMEDIA SELFTEST: timed out"); fflush(stdout); exit(1)
        }
        Task { @MainActor in
            var passed = 0, failed = 0
            func check(_ ok: Bool, _ name: String) {
                if ok { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
                fflush(stdout)
            }
            func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
            @MainActor func js(_ webView: WKWebView?, _ body: String) async -> String {
                guard let webView else { return "no web view" }
                do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
                catch { return "error: \(error.localizedDescription)" }
            }
            @MainActor func waitLoaded(_ tab: Tab, _ timeout: Double = 8) async {
                let end = Date().addingTimeInterval(timeout)
                await sleep(0.2)
                while Date() < end, tab.webView?.isLoading ?? true { await sleep(0.1) }
            }

            let controller = app.openWindow(model: BrowserModel(isPrivate: false))
            let tab = controller.model.newTab(url: URL(string: "about:blank"))
            controller.showSelectedTab()
            let webView = tab.makeWebView()
            await sleep(0.5)

            // Real sites (network): -KiteMediaSiteCheck https://www.netflix.com/,https://… prints
            // each page's title and any "browser not supported" text, then quits.
            if let list = LaunchArguments.string("KiteMediaSiteCheck") {
                for url in list.split(separator: ",").compactMap({ URL(string: String($0)) }) {
                    tab.load(url)
                    await waitLoaded(tab, 15)
                    await sleep(6)
                    let report = await js(tab.webView, """
                      const text = document.body ? document.body.innerText : '';
                      const m = text.match(/[^\\n]{0,60}(not supported|unsupported browser|isn.t supported|update your browser|supported browser|incompatible)[^\\n]{0,80}/i);
                      return JSON.stringify({ title: document.title, url: location.href, unsupported: m ? m[0] : null, text: text.length });
                    """)
                    print("SITE \(url.absoluteString) \(report)")
                    fflush(stdout)
                }
                exit(0)
            }

            // 1. Identity: Safari's exact user agent.
            if let info = NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist"),
               let safari = info["CFBundleShortVersionString"] as? String {
                check(MediaCompat.safariVersion == safari, "Safari version is the installed Safari's (\(MediaCompat.safariVersion) vs \(safari))")
            }
            let ua = await js(webView, "return navigator.userAgent")
            check(ua == "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(MediaCompat.safariVersion) Safari/605.1.15",
                  "user agent is Safari's, byte for byte (\(ua))")
            check(MediaCompat.isVersion("27.0.1") && MediaCompat.isVersion("18.6") && !MediaCompat.isVersion("27") && !MediaCompat.isVersion("x.1"),
                  "version format check")

            // 2. The capability probe.
            let probeURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../Tests/MediaProbe/probe.html").standardizedFileURL
            guard let html = try? String(contentsOf: probeURL, encoding: .utf8) else {
                check(false, "probe page at \(probeURL.path)")
                print("MEDIA SELFTEST: \(passed) passed, \(failed) failed"); exit(1)
            }
            webView.loadHTMLString(html, baseURL: URL(string: "https://kite.test/probe.html?who=kite"))
            var result: [String: Any] = [:]
            for _ in 0..<120 {
                await sleep(0.5)
                if let r = try? await webView.callAsyncJavaScript("return window.__probeResult ? JSON.stringify(window.__probeResult) : null",
                                                                  arguments: [:], in: nil, contentWorld: .page) as? String,
                   let object = try? JSONSerialization.jsonObject(with: Data(r.utf8)) as? [String: Any] {
                    result = object; break
                }
            }
            check(result["probe.done"] as? Bool == true, "probe finished (\(result.count) keys)")
            func value(_ key: String) -> String { result[key].map { "\($0)" } ?? "<missing>" }
            func expect(_ key: String, _ wanted: String, _ what: String) {
                check(value(key) == wanted, "\(what): \(key) = \(value(key))")
            }
            // FairPlay: modern EME (all key system names), legacy WebKitMediaKeys, codecs for 4K/HDR/Atmos.
            for ks in ["com.apple.fps", "com.apple.fps.1_0", "com.apple.fps.2_0", "com.apple.fps.3_0"] { expect("eme.\(ks)", "ok", "FairPlay EME") }
            expect("eme.fps.createMediaKeys", "ok", "FairPlay MediaKeys")
            expect("eme.fps.config.initDataTypes", "cenc,sinf,skd", "FairPlay init data")
            for key in ["legacy.isTypeSupported.fps1", "legacy.isTypeSupported.fps2", "legacy.isTypeSupported.fps3"] { expect(key, "1", "legacy FairPlay") }
            expect("legacy.create", "ok", "legacy WebKitMediaKeys")
            for codec in ["avc-high-5.1", "hevc-main10-L153", "dv-p5-uhd", "dv-p8"] { expect("eme.fps.video.\(codec)", "1 caps", "FairPlay video") }
            for codec in ["ec-3", "aac-lc"] { expect("eme.fps.audio.\(codec)", "1 caps", "FairPlay audio") }
            // Streams: MSE / ManagedMediaSource for HEVC/DV/VP9 4K and Dolby audio; native HLS.
            for source in ["MSE", "MMS"] {
                for codec in ["hevc-main10-L153", "hevc-2160p60", "dv-p5-uhd", "eotf-pq", "vp9-2160p-webm", "vp9-p2", "ec-3", "ec-3-joc", "opus-webm"] {
                    expect("\(source).\(codec)", "1", "\(source)")
                }
            }
            expect("canPlayType.application/vnd.apple.mpegurl", "maybe", "native HLS")
            for key in ["decodingInfo.media-source.hevc-2160p-hdr10", "decodingInfo.media-source.dv-2160p", "decodingInfo.media-source.vp9-2160p60-hdr",
                        "decodingInfo.file.hevc-2160p-hdr10"] {
                check(value(key).hasPrefix("1"), "Media Capabilities: \(key) = \(value(key))")
            }
            // Player features.
            expect("pip.document.pictureInPictureEnabled", "1", "picture in picture")
            expect("airplay.webkitShowPlaybackTargetPicker", "function", "AirPlay")
            expect("mediaSession.seekto", "ok", "Media Session")
            expect("autoplay.muted-video", "played", "muted autoplay")
            expect("autoplay.audible-audio", "error:NotAllowedError", "audible autoplay needs a click (Safari's policy)")
            // Safari identity.
            expect("global.safari.detect", "1", "window.safari detection snippet")
            expect("global.safari.pushNotification.permission", #"{"deviceToken":null,"permission":"default"}"#, "safari.pushNotification")
            expect("global.safari.pushNotification.lengths", "0,0,permission,requestPermission,false", "native-looking safari functions")
            expect("global.safari.pushNotification.permission.native", "1", "native-looking safari functions")
            expect("global.webkit", "undefined", "no window.webkit on web pages")
            expect("Function.toString.native", "function toString() {\n    [native code]\n}", "Function.prototype.toString looks native")
            // The bodies VideoSniffer looks at: no trace on Response.prototype (Request's has the same ones, untouched).
            let bodies = await js(webView, """
              await fetch('data:text/plain,x').catch(() => {});   // it starts with the first one
              const look = (proto, name) => {
                const d = Object.getOwnPropertyDescriptor(proto, name), f = d.value ?? d.get;
                return [d.writable, d.enumerable, d.configurable, typeof d.set, f.name, f.length, 'prototype' in f, Object.getOwnPropertyNames(f).sort(), Function.prototype.toString.call(f)].join('|');
              };
              const names = ['text', 'arrayBuffer', 'blob', 'bytes', 'json', 'body'].filter(n => n in Request.prototype);
              const odd = names.filter(n => look(Response.prototype, n) !== look(Request.prototype, n));
              return names.length + ' ' + odd.map(n => look(Response.prototype, n) + ' not ' + look(Request.prototype, n)).join();
            """)
            check(bodies == "6 ", "Response's body methods look native (\(bodies))")
            // Native WebKit fullscreen methods preserve Safari’s signatures.
            for key in ["requestFullscreen", "webkitRequestFullscreen", "exitFullscreen", "webkitEnterFullscreen", "fullscreenElement.getter"] {
                expect("fullscreen.\(key).native", "1", "fullscreen API looks native")
            }
            expect("fullscreen.lengths", "0,requestFullscreen,0,webkitEnterFullscreen,1,get fullscreenElement,false", "fullscreen function names/lengths")
            expect("fullscreen.webkitSupportsFullscreen", "0", "webkitSupportsFullscreen is WebKit's own")
            expect("ua.safariVersion", MediaCompat.safariVersion, "probe sees Safari's version")

            // Every key equal to Safari's (scripts/media-probe.sh writes the baseline).
            if let path = LaunchArguments.string("KiteMediaBaseline"),
               let data = FileManager.default.contents(atPath: path),
               let safari = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Known, documented differences (docs/streaming.md): Apple Pay needs Apple's merchant setup.
                let noise: Set<String> = ["probe.who", "ua.hardwareConcurrency", "global.ApplePaySession"]
                var differing: [String] = []
                for key in Set(safari.keys).union(result.keys).subtracting(noise).sorted() {
                    let a = safari[key].map { "\($0)" } ?? "<missing>", b = result[key].map { "\($0)" } ?? "<missing>"
                    if a != b { differing.append("\(key): safari=\(a) kite=\(b)") }
                }
                for line in differing { print("       differs \(line)") }
                check(differing.isEmpty, "probe equals Safari's on all \(safari.count) keys (\(differing.count) differ)")
            }

            // 3. window.webkit only on kite:// pages, the bridge keeps working there.
            tab.load(URL(string: "kite://settings")!)
            await waitLoaded(tab)
            let bridge = await js(webView, "try { const s = await webkit.messageHandlers.kite.postMessage({cmd: 'settings.get', args: {}}); return typeof s } catch (e) { return 'error ' + e }")
            check(bridge == "object", "kite:// page has its bridge (\(bridge))")
            // Simulated loads get real history entries (loadHTMLString's don't).
            webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://kite.test/web")!), responseHTML: "<p>web</p>")
            await waitLoaded(tab)
            check(await js(webView, "return typeof window.webkit") == "undefined", "web page after a kite:// page: no window.webkit")
            tab.goBack()
            await waitLoaded(tab)
            await sleep(0.3)
            let back = await js(webView, "try { const s = await webkit.messageHandlers.kite.postMessage({cmd: 'settings.get', args: {}}); return typeof s } catch (e) { return 'error ' + e }")
            check(webView.url?.scheme == "kite" && back == "object", "back to the kite:// page: bridge works (\(back), \(webView.url?.absoluteString ?? "nil"))")
            tab.goForward()
            await waitLoaded(tab)
            await sleep(0.3)
            check(await js(webView, "return typeof window.webkit") == "undefined", "forward to the web page: no window.webkit")
            let frame = await js(webView, """
              const f = document.createElement('iframe'); f.srcdoc = '<p>x</p>'; document.body.append(f);
              await new Promise(r => f.onload = r);
              return [typeof f.contentWindow.webkit, typeof f.contentWindow.safari].join()
            """)
            check(frame == "undefined,object", "subframes: no window.webkit, Safari's window.safari (\(frame))")

            // 4. In-window fullscreen keeps a playing video playing, at its size.
            webView.loadHTMLString("""
              <div id=box style="width:320px;height:180px"><video id=v muted playsinline width=320 height=180></video></div>
              <script>
                const c = document.createElement('canvas'); c.width = 640; c.height = 360;
                const g = c.getContext('2d'); let n = 0;
                (function draw() { g.fillStyle = `hsl(${n++ % 360},80%,50%)`; g.fillRect(0, 0, 640, 360); requestAnimationFrame(draw); })();
                v.srcObject = c.captureStream(30);
              </script>
            """, baseURL: URL(string: "https://kite.test/video"))
            await waitLoaded(tab)
            let playing = await js(webView, "await v.play(); const t = v.currentTime; await new Promise(r => setTimeout(r, 400)); return v.currentTime > t && !v.paused")
            check(playing == "1", "test video plays (\(playing))")
            let full = await js(webView, """
              await box.requestFullscreen();
              const t = v.currentTime; await new Promise(r => setTimeout(r, 600));
              return [document.fullscreenElement === box, !v.paused && v.currentTime > t, v.videoWidth + 'x' + v.videoHeight, Math.round(box.getBoundingClientRect().width) === innerWidth].join()
            """)
            check(full == "true,true,640x360,true", "fullscreen: still playing, full resolution, fills the page (\(full))")
            check(PageFullscreen.shared.isFullscreen(webView), "fullscreen web view covers the window (in window: \(webView.window != nil))")
            let after = await js(webView, "await document.exitFullscreen(); const t = v.currentTime; await new Promise(r => setTimeout(r, 400)); return [!v.paused && v.currentTime > t, v.getBoundingClientRect().width].join()")
            check(after == "true,320", "after fullscreen: still playing, original size (\(after))")

            // 5. Now Playing (media keys, Control Center) for audible media.
            let nowPlaying = NSSelectorFromString("_hasActiveNowPlayingSession")
            if webView.responds(to: nowPlaying) {
                let started = await js(webView, """
                  const rate = 8000, n = rate * 10, b = new DataView(new ArrayBuffer(44 + n));
                  const w = (o, s) => { for (let i = 0; i < s.length; i++) b.setUint8(o + i, s.charCodeAt(i)); };
                  w(0, 'RIFF'); b.setUint32(4, 36 + n, true); w(8, 'WAVEfmt '); b.setUint32(16, 16, true); b.setUint16(20, 1, true);
                  b.setUint16(22, 1, true); b.setUint32(24, rate, true); b.setUint32(28, rate, true); b.setUint16(32, 1, true);
                  b.setUint16(34, 8, true); w(36, 'data'); b.setUint32(40, n, true);
                  for (let i = 0; i < n; i++) b.setUint8(44 + i, 128);
                  window.silent = new Audio(URL.createObjectURL(new Blob([b], { type: 'audio/wav' })));
                  navigator.mediaSession.metadata = new MediaMetadata({ title: 'Kite self-test', artist: 'Kite' });
                  try { await silent.play(); return 'playing'; } catch (e) { return 'error ' + e.name; }
                """)
                var active = false
                for _ in 0..<20 where !active {
                    await sleep(0.25)
                    active = (webView.value(forKey: "_hasActiveNowPlayingSession") as? Bool) ?? false
                }
                check(started == "playing" && active, "audible media becomes the Now Playing session (\(started), active \(active))")
                _ = await js(webView, "silent.pause(); return 1")
            } else {
                print("  skip Now Playing (no _hasActiveNowPlayingSession)")
            }

            // 6. Private windows (ephemeral data store) get FairPlay too, like Safari's.
            let privateWindow = app.openWindow(model: BrowserModel(isPrivate: true))
            let privateTab = privateWindow.model.newTab(url: URL(string: "about:blank"))
            privateWindow.showSelectedTab()
            let privateView = privateTab.makeWebView()
            privateView.loadHTMLString("<p>private</p>", baseURL: URL(string: "https://kite.test/private"))
            await waitLoaded(privateTab)
            let privateFPS = await js(privateView, """
              try {
                const a = await navigator.requestMediaKeySystemAccess('com.apple.fps', [{ initDataTypes: ['cenc', 'skd'], videoCapabilities: [{ contentType: 'video/mp4; codecs="hvc1.2.4.L153.B0"' }] }]);
                await a.createMediaKeys();
                return ['ok', typeof window.safari, typeof window.webkit].join();
              } catch (e) { return 'error ' + e.name; }
            """)
            check(!privateView.configuration.websiteDataStore.isPersistent && privateFPS == "ok,object,undefined",
                  "private window: FairPlay HEVC keys, Safari identity (\(privateFPS))")
            privateWindow.close()

            print("MEDIA SELFTEST: \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }
}
#endif
