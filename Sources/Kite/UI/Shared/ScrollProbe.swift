#if DEBUG
import AppKit
import WebKit
import ImageIO
import UniformTypeIdentifiers

/// `Kite -KiteBackground YES -KiteCapturable YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO
///  -interface arc|brave -KiteScrollProbe heavy|feed|<url> [-KiteScrollProbeFlicks 8] [-KiteScrollProbeLoadScroll YES]`
///
/// Scrolling smoothness, measured off-screen. Loads a page (a generated heavy
/// fixture: 300 image cards, a blurred sticky header, a scroll listener; `feed`:
/// the same, growing as it scrolls, like a timeline), then plays real trackpad
/// flicks into the window the way AppKit delivers them (scroll-wheel events with
/// gesture and momentum phases, ~120 Hz, through `NSApplication.sendEvent` and the
/// main thread, so anything the main thread does delays them like real input),
/// plus keyboard scrolling (↓, space, ⌘↑). Measures:
/// - UI main thread: display-link gaps (missed frames) while scrolling;
/// - the page: rendering updates (rAF) per second, long frames, scroll events;
/// - presented scroll position: a display link off the main thread samples the
///   web view's scrolled layer every frame (UI-side compositing) and counts frames
///   where scrolling was in flight but the position didn't move (hitches);
/// - CPU of the UI process (and its main thread) and of the page's web process.
/// Prints one `SCROLLPROBE {json}` line per scenario and exits.
@MainActor
enum ScrollProbe {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, let target = LaunchArguments.string("KiteScrollProbe"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        AdaptiveFrameRate.forceHighRefreshForTesting = true   // the off-screen window has no screen
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            let runner = Runner(controller: controller, target: target)
            await runner.run()
            fflush(stdout)
            try? await Task.sleep(nanoseconds: 200_000_000)
            exit(0)
        }
    }

    // MARK: Fixtures

    static func fixtureDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kite-scrollprobe")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 40 noisy photos (1200×750 JPEG, ~200 KB: real decode and tile cost) and 12 avatars.
    static func writeImages(to dir: URL) {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> UInt8 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return UInt8(truncatingIfNeeded: seed) }
        func write(_ name: String, _ w: Int, _ h: Int, hue: CGFloat) {
            let url = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return }
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let data = ctx.data else { return }
            let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
            let base = NSColor(hue: hue, saturation: 0.55, brightness: 0.8, alpha: 1)
            let r0 = Double(base.redComponent), g0 = Double(base.greenComponent), b0 = Double(base.blueComponent)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let t = Double(x + y) / Double(w + h)
                    let n = Double(rnd()) / 255 * 0.35
                    px[i] = UInt8(min(255, (r0 * (1 - t) + 0.2 * t + n) * 200))
                    px[i + 1] = UInt8(min(255, (g0 * (1 - t) + 0.5 * t + n) * 200))
                    px[i + 2] = UInt8(min(255, (b0 * (1 - t) + 0.7 * t + n) * 200))
                    px[i + 3] = 255
                }
            }
            guard let image = ctx.makeImage(),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        for i in 0..<40 { write("p\(i).jpg", 1200, 750, hue: CGFloat(i) / 40) }
        for i in 0..<12 { write("a\(i).jpg", 96, 96, hue: CGFloat(i) / 12) }
    }

    static func card(_ i: Int) -> String {
        let words = "Kite scrolls this timeline with momentum at the display's own rate while images decode and the header blurs what passes under it"
            .split(separator: " ")
        var text = ""
        for k in 0..<(18 + i % 23) { text += words[(i * 7 + k) % words.count] + " " }
        let image = i % 3 == 2 ? "" : "<img class=photo src='p\(i % 40).jpg' width=1200 height=750\(i > 12 ? " loading=lazy" : "")>"
        return """
        <article class=card><header><img class=avatar src='a\(i % 12).jpg'><b>User \(i)</b> <span>@user\(i) · \(i % 59 + 1)m</span></header>
        <p>\(text)</p>\(image)<footer><button>♡ \(i * 13 % 997)</button><button>↻ \(i * 7 % 311)</button><button>💬 \(i % 89)</button></footer></article>
        """
    }

    static func page(feed: Bool) -> String {
        let cards = (0..<(feed ? 60 : 300)).map(card).joined(separator: "\n")
        let growth = feed ? """
        let n = 60;
        const more = () => { const f = document.createDocumentFragment(); const t = document.createElement('template');
          for (let k = 0; k < 20; k++) t.innerHTML += window.cardHTML(n++); main.appendChild(t.content); };
        window.cardHTML = (i) => `\(card(0).replacingOccurrences(of: "`", with: "\\`"))`.replaceAll('User 0', 'User ' + i).replaceAll('p0.jpg', 'p' + (i % 40) + '.jpg');
        addEventListener('scroll', () => { if (innerHeight + scrollY > document.body.scrollHeight - 2500 && n < 2000) more(); }, { passive: true });
        """ : ""
        return """
        <!doctype html><html><head><meta charset=utf-8><title>Scroll probe</title><style>
        body { margin: 0; font: 15px -apple-system, sans-serif; background: #f5f6f8; color: #111; }
        .top { position: sticky; top: 0; z-index: 5; height: 54px; display: flex; align-items: center; padding: 0 20px;
               background: rgba(255,255,255,.72); -webkit-backdrop-filter: blur(16px); backdrop-filter: blur(16px);
               border-bottom: 1px solid rgba(0,0,0,.08); transition: height .2s; }
        .top.shrunk { height: 44px; }
        nav { position: fixed; left: 0; top: 54px; width: 200px; bottom: 0; padding: 20px; box-sizing: border-box; }
        nav a { display: block; padding: 10px 12px; border-radius: 20px; color: #111; text-decoration: none; font-weight: 600; }
        main { margin-left: 220px; max-width: 640px; padding: 12px 0 200px; }
        .card { background: #fff; border-radius: 16px; box-shadow: 0 1px 3px rgba(0,0,0,.08), 0 8px 24px rgba(0,0,0,.06);
                margin: 12px 0; padding: 14px 16px; }
        .card header { display: flex; align-items: center; gap: 8px; } .card header span { color: #667; }
        .avatar { width: 40px; height: 40px; border-radius: 50%; object-fit: cover; }
        .photo { width: 100%; height: auto; border-radius: 14px; display: block; }
        footer { display: flex; gap: 24px; margin-top: 10px; } button { border: 0; background: none; color: #556; font: inherit; }
        aside { position: fixed; right: 20px; top: 74px; width: 220px; padding: 16px; border-radius: 16px; background: #fff;
                box-shadow: 0 1px 3px rgba(0,0,0,.08); }
        </style></head><body>
        <div class=top id=top><b>Home</b></div>
        <nav><a href=#>Home</a><a href=#>Explore</a><a href=#>Notifications</a><a href=#>Messages</a><a href=#>Profile</a></nav>
        <aside><b>Trends</b><p>#scrolling</p><p>#promotion</p><p>#webkit</p></aside>
        <main id=main>\(cards)</main>
        <script>
        const top = document.getElementById('top'), main = document.getElementById('main');
        addEventListener('scroll', () => top.classList.toggle('shrunk', scrollY > 100), { passive: true });
        \(growth)
        </script></body></html>
        """
    }

    // MARK: Runner

    @MainActor final class Runner {
        let controller: BrowserWindowController
        let target: String
        var model: BrowserModel { controller.model }
        init(controller: BrowserWindowController, target: String) { self.controller = controller; self.target = target }

        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

        func js(_ webView: WKWebView, _ source: String) async -> Any? {
            await withCheckedContinuation { done in
                webView.evaluateJavaScript(source) { value, _ in done.resume(returning: value) }
            }
        }

        func run() async {
            let dir = ScrollProbe.fixtureDir()
            ScrollProbe.writeImages(to: dir)
            for name in ["heavy", "feed"] {
                try? ScrollProbe.page(feed: name == "feed").write(to: dir.appendingPathComponent("\(name).html"), atomically: true, encoding: .utf8)
            }
            // Fixtures are served over http by the harness (`python3 -m http.server` in the fixture folder).
            let url = URL(string: target)!
            // Warm the web content process on a blank page first (like a spare web view).
            let tab = model.newTab(url: nil, select: true)
            let webView = tab.makeWebView()
            controller.showSelectedTab()
            webView.loadHTMLString("<p>warm</p>", baseURL: nil)
            for _ in 0..<100 where webView.isLoading { await sleep(0.02) }
            await sleep(0.5)
            var json: [String: Any] = ["interface": Preferences.shared.interface.rawValue, "target": target,
                                       "displayAsleep": CGDisplayIsAsleep(CGMainDisplayID()) != 0]
            // 1. The load itself: main-thread stalls and CPU from the load call to `load` + 1 s.
            json["load"] = await measure(webView, label: "load", raf: false) {
                let start = CACurrentMediaTime()
                if url.isFileURL { webView.loadFileURL(url, allowingReadAccessTo: dir) } else { webView.load(URLRequest(url: url)) }
                await self.sleep(0.05)
                for _ in 0..<600 where webView.isLoading { await self.sleep(0.02) }
                json["load_s"] = CACurrentMediaTime() - start
                await self.sleep(1.0)
            }
            json["features"] = ["ScrollAnimatorEnabled", "PreferPageRenderingUpdatesNear60FPSEnabled", "EventHandlerDrivenSmoothKeyboardScrollingEnabled",
                                "MomentumScrollingAnimatorEnabled", "ThreadedScrollingEnabled"].map { key -> String in
                let features = (WKPreferences.self as AnyObject).value(forKey: "_features") as? [NSObject] ?? []
                guard let feature = features.first(where: { ($0.value(forKey: "key") as? String) == key }) else { return key + "=?" }
                let sel = NSSelectorFromString("_isEnabledForFeature:")
                typealias G = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
                let imp = class_getInstanceMethod(WKPreferences.self, sel).map(method_getImplementation)
                let on = imp.map { unsafeBitCast($0, to: G.self)(webView.configuration.preferences, sel, feature) } ?? false
                return key + "=" + (on ? "1" : "0")
            }.joined(separator: ",")
            json["page"] = await js(webView, "location.href + ' h=' + document.documentElement.scrollHeight + ' imgs=' + document.images.length") ?? "?"
            if LaunchArguments.bool("KiteScrollProbeDump") { dump(webView) }
            // 2. Script-driven scrolling (smooth-scroll libraries, scrollIntoView polyfills):
            // the page scrolls itself every animation frame, 3 s down, 1 s up.
            json["jsscroll"] = await measure(webView, label: "jsscroll") {
                _ = await self.js(webView, """
                  (() => { const t0 = performance.now(), y0 = scrollY; const step = (t) => { const e = t - t0; if (e > 4000) return;
                    scrollTo(0, y0 + (e < 3000 ? e * 1.4 : 4200 - (e - 3000) * 3)); requestAnimationFrame(step); }; requestAnimationFrame(step); return 1; })()
                  """)
                await self.sleep(LaunchArguments.bool("KiteScrollProbeLong") ? 4.1 : 4.1)
            }
            // 2b. The same while the user scrolls (a smooth-scroll library follows the wheel): input
            // every 50 ms, so AdaptiveFrameRate renders at the display's rate.
            _ = await js(webView, "scrollTo(0, 0)")
            json["jsscroll_input"] = await measure(webView, label: "jsscroll_input") {
                _ = await self.js(webView, """
                  (() => { const t0 = performance.now(), y0 = scrollY; const step = (t) => { const e = t - t0; if (e > 4000) return;
                    scrollTo(0, y0 + (e < 3000 ? e * 1.4 : 4200 - (e - 3000) * 3)); requestAnimationFrame(step); }; requestAnimationFrame(step); return 1; })()
                  """)
                for _ in 0..<82 {
                    if let window = webView.window { AdaptiveFrameRate.noteInput(in: window) }
                    await self.sleep(0.05)
                }
            }
            json["rendersNear60_after_input"] = WebFeatureFlags.rendersNear60(webView) ?? false
            await sleep(AdaptiveFrameRate.calmSeconds + 0.3)
            json["rendersNear60_after_calm"] = WebFeatureFlags.rendersNear60(webView) ?? false
            // 3. Nothing moving: what a still page costs (must not change).
            json["idle"] = await measure(webView, label: "idle", raf: false) { await self.sleep(3) }
            // 4. A page animating by script (canvas game, chart, ad, JS-driven transition): 3 s.
            json["anim"] = await measure(webView, label: "anim") {
                _ = await self.js(webView, """
                  (() => { const c = document.createElement('canvas'); c.width = 600; c.height = 300;
                    c.style.cssText = 'position:fixed;right:20px;bottom:20px;z-index:9;width:300px;height:150px';
                    document.body.appendChild(c); const g = c.getContext('2d'); const t0 = performance.now();
                    const box = document.createElement('div'); box.style.cssText = 'position:fixed;left:240px;bottom:20px;height:20px;background:#39f;z-index:9';
                    document.body.appendChild(box);
                    const step = (t) => { const e = t - t0; if (e > 3000) { c.remove(); box.remove(); return; }
                      g.fillStyle = '#fff'; g.fillRect(0, 0, 600, 300); g.fillStyle = '#e33';
                      for (let i = 0; i < 40; i++) g.fillRect((e / 3 + i * 37) % 600, 150 + 100 * Math.sin(e / 300 + i), 12, 12);
                      box.style.width = (100 + 200 * Math.abs(Math.sin(e / 500))) + 'px';
                      requestAnimationFrame(step); }; requestAnimationFrame(step); return 1; })()
                  """)
                await self.sleep(3.1)
            }
            // 5. Trackpad flicks and keyboard scrolling: only with the display awake
            // (WebKit's scrolling runs off the display's refresh).
            if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                _ = await js(webView, "scrollTo(0, 0)")
                let flicks = Int(LaunchArguments.string("KiteScrollProbeFlicks") ?? "") ?? 8
                json["trackpad"] = await measure(webView, label: "trackpad") { await self.flicks(webView, count: flicks) }
                json["keys"] = await measure(webView, label: "keys") { await self.keyboard(webView) }
            }
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                print("SCROLLPROBE \(line)")
            }
        }

        // MARK: Input

        /// Scroll-wheel event as a trackpad sends it (pixel deltas, continuous, phases).
        func wheel(_ webView: WKWebView, dy: Double, phase: Int64, momentum: Int64) -> NSEvent? {
            guard let window = webView.window,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(dy.rounded()), wheel2: 0, wheel3: 0) else { return nil }
            let local = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
            let screen = window.convertPoint(toScreen: local)
            let height = NSScreen.screens.first?.frame.height ?? 0
            cg.location = CGPoint(x: screen.x, y: height - screen.y)
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(dy.rounded()))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return NSEvent(cgEvent: cg)
        }

        /// Sends `events` at 120 Hz from a background clock through the main queue
        /// (a busy main thread delays them, as it delays real input).
        func play(_ webView: WKWebView, _ events: [(Double, Int64, Int64)]) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let queue = DispatchQueue(label: "scrollprobe.clock", qos: .userInteractive)
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                var index = 0
                let total = events.count
                timer.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333), leeway: .nanoseconds(200_000))
                timer.setEventHandler {
                    let i = index
                    index += 1
                    if i >= total { timer.cancel(); DispatchQueue.main.async { done.resume() }; return }
                    let (dy, phase, momentum) = events[i]
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if let event = self.wheel(webView, dy: dy, phase: phase, momentum: momentum) {
                                // As a real event would through the app's event monitor (sendEvent skips it).
                                if let window = webView.window { AdaptiveFrameRate.noteInput(in: window) }
                                if Runner.direct { webView.scrollWheel(with: event) } else { webView.window?.sendEvent(event) }
                            }
                        }
                    }
                }
                timer.resume()
            }
        }

        /// A real flick: ~12 finger frames, then ~1 s of momentum decaying ~5%/frame.
        func flick(down: Bool, strength: Double) -> [(Double, Int64, Int64)] {
            let sign: Double = down ? -1 : 1
            var events: [(Double, Int64, Int64)] = [(0, 128, 0)]   // mayBegin
            events.append((sign * 4, 1, 0))                         // began
            for k in 0..<12 { events.append((sign * strength * Double(k + 2) / 8, 2, 0)) }
            events.append((0, 4, 0))                                // ended
            var v = strength * 1.6
            events.append((sign * v, 0, 1))                         // momentum began
            while v > 0.5 { v *= 0.955; events.append((sign * v.rounded(), 0, 2)) }
            events.append((0, 0, 3))                                // momentum ended
            return events
        }

        static let direct = LaunchArguments.bool("KiteScrollProbeDirect")

        func flicks(_ webView: WKWebView, count: Int) async {
            if LaunchArguments.bool("KiteScrollProbeDump") {
                let w = controller.window!
                print("WINDOW frame \(w.frame) screen \(w.screen?.frame ?? .zero) visible \(w.isVisible) occl \(w.occlusionState.rawValue)")
            }
            for k in 0..<count {
                // Mostly down (into unpainted content), every third flick back up.
                let down = k % 3 != 2
                await play(webView, flick(down: down, strength: down ? 34 : 22))
                await sleep(0.12)
                if LaunchArguments.bool("KiteScrollProbeDump") { print("FLICK \(k) y=\(await js(webView, "scrollY") ?? "?")") }
            }
        }

        func keyboard(_ webView: WKWebView) async {
            controller.window?.makeFirstResponder(webView)
            func press(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                                       characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
                    if let window = webView.window { AdaptiveFrameRate.noteInput(in: window) }
                    type == .keyDown ? webView.keyDown(with: event) : webView.keyUp(with: event)
                }
            }
            let down = String(UnicodeScalar(NSDownArrowFunctionKey)!), up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
            for _ in 0..<4 { press(down, 125); await sleep(0.25) }
            for _ in 0..<3 { press(" ", 49); await sleep(0.45) }
            press(up, 126, [.command, .numericPad, .function]); await sleep(0.6)   // ⌘↑: to the top
            press(" ", 49); await sleep(0.45)
        }

        // MARK: Measurement

        func measure(_ webView: WKWebView, label: String, raf: Bool = true, _ body: () async -> Void) async -> [String: Any] {
            if raf { _ = await js(webView, """
            (() => { const s = window.__probe = { frames: [], scrolls: 0, long: 0 };
              let last = 0; const tick = (t) => { if (!s.on) return; s.frames.push(t); requestAnimationFrame(tick); };
              s.on = true; requestAnimationFrame(tick);
              addEventListener('scroll', () => s.scrolls++, { passive: true });
              try { new PerformanceObserver(l => { for (const e of l.getEntries()) s.long += e.duration; }).observe({ entryTypes: ['longtask'] }); } catch (e) {}
              return 1; })()
            """) }
            let stalls = StallMeter()
            stalls.start()
            let main = FrameCounter(), presented = PresentationSampler(webView: webView)
            main.start(on: controller.window!.contentView!)
            presented.start()
            let ui0 = cpuSelf(), mt0 = cpuMainThread(), wp = webPID(webView), wp0 = cpu(pid: wp)
            let t0 = CACurrentMediaTime()
            await body()
            await sleep(0.3)
            let elapsed = CACurrentMediaTime() - t0
            let ui1 = cpuSelf(), mt1 = cpuMainThread(), wp1 = cpu(pid: wp)
            let mainResult = main.stop()
            let pres = presented.stop()
            let stall = stalls.stop()
            let page = !raf ? nil : await js(webView, """
            (() => { const s = window.__probe; s.on = false; const f = s.frames; let d = [];
              for (let i = 1; i < f.length; i++) d.push(f[i] - f[i-1]);
              d.sort((a, b) => a - b); const med = d.length ? d[d.length >> 1] : 0; const p95 = d.length ? d[Math.floor(d.length * .95)] : 0;
              const long = d.filter(x => x > 25).length;
              return JSON.stringify({ raf: f.length, raf_med_ms: med, raf_p95_ms: p95, raf_over25: long, scrolls: s.scrolls, longtask_ms: s.long, y: scrollY }); })()
            """) as? String
            var out: [String: Any] = [
                "elapsed_s": elapsed,
                "ui_cpu_ms": ui1 - ui0, "ui_main_cpu_ms": mt1 - mt0, "web_cpu_ms": wp1 - wp0,
                "main_frames": mainResult.frames, "main_dropped": mainResult.dropped, "main_worst_ms": mainResult.worst, "hz": mainResult.hz,
                "pres_frames": pres.frames, "pres_moving": pres.moving, "pres_hitches": pres.hitches, "pres_hitch_frames": pres.hitchFrames,
                "pres_worst_gap_ms": pres.worstGap, "pres_layer": pres.layerName,
                "stall_over8": stall.over8, "stall_over16": stall.over16, "stall_over33": stall.over33,
                "stall_ms": stall.blockedMs, "stall_max_ms": stall.maxMs, "stall_pings": stall.pings,
            ]
            if let page, let data = page.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (k, v) in obj { out["page_" + k] = v }
            }
            return out
        }

        func webPID(_ webView: WKWebView) -> pid_t {
            (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        }

        func cpu(pid: pid_t) -> Double {
            guard pid > 0 else { return 0 }
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { return 0 }
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            return Double(info.ri_user_time + info.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e6
        }

        func cpuSelf() -> Double { cpu(pid: getpid()) }

        func cpuMainThread() -> Double {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let thread = pthread_mach_thread_np(pthread_self())
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
            }
            guard kr == KERN_SUCCESS else { return 0 }
            return Double(info.user_time.seconds + info.system_time.seconds) * 1000
                + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
        }

        func dump(_ webView: WKWebView) {
            func walk(_ layer: CALayer, _ depth: Int) {
                guard depth < 22 else { return }
                let name = String(describing: type(of: layer))
                var extra = ""
                if name.contains("Backdrop") || name.contains("Chameleon") || layer.mask != nil || layer.shadowOpacity > 0 {
                    extra = " hidden=\(layer.isHidden) op=\(layer.opacity) enabled=\(layer.value(forKey: "enabled") ?? "-") filters=\(layer.filters?.map { "\($0)" } ?? []) mask=\(layer.mask.map { "\(type(of: $0))" } ?? "-") shadow=\(layer.shadowOpacity)/\(layer.shadowPath != nil)"
                }
                print(String(repeating: "  ", count: depth) + "\(name) \(layer.name ?? "") b=\(layer.bounds) p=\(layer.position) mask=\(layer.masksToBounds) r=\(layer.cornerRadius) opaque=\(layer.isOpaque) subs=\(layer.sublayers?.count ?? 0)\(extra)")
                for sub in (layer.sublayers ?? []).prefix(6) { walk(sub, depth + 1) }
            }
            if let root = controller.window?.contentView?.superview?.layer { walk(root, 0) }
            print("SCROLLTREE \(webView.value(forKey: "_scrollingTreeAsText") ?? "nil")")
        }
    }

    /// Main-thread responsiveness without a display: a background thread queues a
    /// no-op on the main queue every 2 ms and times how long it waits (what a wheel
    /// event or a layer-tree commit from the web process waits for).
    final class StallMeter: @unchecked Sendable {
        struct Result { var pings = 0, over8 = 0, over16 = 0, over33 = 0; var blockedMs = 0.0, maxMs = 0.0 }
        private var result = Result()
        private var running = true
        private let lock = NSLock()
        private var thread: Thread?

        func start() {
            let thread = Thread { [self] in
                let semaphore = DispatchSemaphore(value: 0)
                while true {
                    lock.lock(); let on = running; lock.unlock()
                    if !on { break }
                    let t0 = CACurrentMediaTime()
                    DispatchQueue.main.async { semaphore.signal() }
                    semaphore.wait()
                    let ms = (CACurrentMediaTime() - t0) * 1000
                    lock.lock()
                    result.pings += 1
                    if ms > 8.33 { result.over8 += 1; result.blockedMs += ms }
                    if ms > 16.7 { result.over16 += 1 }
                    if ms > 33.3 { result.over33 += 1 }
                    result.maxMs = max(result.maxMs, ms)
                    lock.unlock()
                    usleep(2000)
                }
            }
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }

        func stop() -> Result {
            lock.lock(); defer { lock.unlock() }
            running = false
            return result
        }
    }

    /// Main-thread display link: frames and gaps.
    final class FrameCounter: NSObject {
        struct Result { var frames = 0, dropped = 0; var worst = 0.0, hz = 0.0 }
        private var link: AnyObject?   // CADisplayLink (macOS 14)
        private var last: CFTimeInterval = 0
        private var result = Result()

        @MainActor func start(on view: NSView) {
            guard #available(macOS 14, *) else { return }
            let link = view.displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick(_ object: AnyObject) {
            guard #available(macOS 14, *), let link = object as? CADisplayLink else { return }
            let period = link.targetTimestamp - link.timestamp
            if period > 0 { result.hz = max(result.hz, (1 / period).rounded()) }
            if last > 0, period > 0 {
                let gap = link.timestamp - last
                result.frames += 1
                let missed = Int((gap / period).rounded()) - 1
                if missed > 0 { result.dropped += missed }
                result.worst = max(result.worst, gap * 1000)
            }
            last = link.timestamp
        }

        @MainActor func stop() -> Result { if #available(macOS 14, *) { (link as? CADisplayLink)?.invalidate() }; link = nil; return result }
    }

    /// Samples the web view's scrolled layer off the main thread at every display
    /// frame. A hitch: the position stood still for ≥1 frame between two frames
    /// where it moved (scrolling in flight, a frame not delivered).
    final class PresentationSampler: NSObject, @unchecked Sendable {
        struct Result { var frames = 0, moving = 0, hitches = 0, hitchFrames = 0; var worstGap = 0.0; var layerName = "" }
        private var thread: Thread?
        private var link: AnyObject?   // CADisplayLink (macOS 14)
        private let lock = NSLock()
        private var result = Result()
        private weak var scrolled: CALayer?
        private var lastValue: CGFloat = .nan
        private var still = 0
        private var lastMove: CFTimeInterval = 0
        private let screen: NSScreen?

        @MainActor init(webView: WKWebView) {
            screen = webView.window?.screen ?? NSScreen.screens.first
            super.init()
            scrolled = Self.findScrolledLayer(webView.layer)
            result.layerName = scrolled.map { "\(type(of: $0)):\($0.name ?? "")" } ?? "none"
        }

        /// The layer whose bounds origin (UI-side compositing: the scroll container's
        /// contents) or position moves when the page scrolls: the tallest descendant.
        @MainActor static func findScrolledLayer(_ root: CALayer?) -> CALayer? {
            var best: CALayer?
            func walk(_ layer: CALayer, _ depth: Int) {
                guard depth < 30 else { return }
                if layer.bounds.height > (best?.bounds.height ?? 0) * 1.0001, layer.bounds.height > 3000 { best = layer }
                for sub in layer.sublayers ?? [] { walk(sub, depth + 1) }
            }
            if let root { walk(root, 0) }
            return best
        }

        func value() -> CGFloat {
            guard let layer = scrolled else { return .nan }
            // Scrolled contents move by position (frame origin) in the scroll container.
            return layer.position.y + (layer.superlayer?.bounds.origin.y ?? 0) * 100_000
        }

        @MainActor func start() {
            guard #available(macOS 14, *), let screen, scrolled != nil else { return }
            let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            self.link = link
            let thread = Thread { [weak self] in
                guard #available(macOS 14, *), let self, let link = self.link as? CADisplayLink else { return }
                link.add(to: .current, forMode: .default)
                while !Thread.current.isCancelled { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
                link.invalidate()
            }
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }

        @objc private func tick(_ object: AnyObject) {
            guard #available(macOS 14, *), let link = object as? CADisplayLink else { return }
            lock.lock(); defer { lock.unlock() }
            let v = value()
            result.frames += 1
            if lastValue.isNaN { lastValue = v; return }
            if v != lastValue {
                result.moving += 1
                if still > 0, link.timestamp - lastMove < 0.25 {
                    result.hitches += 1
                    result.hitchFrames += still
                    result.worstGap = max(result.worstGap, (link.timestamp - lastMove) * 1000)
                }
                still = 0
                lastMove = link.timestamp
            } else if lastMove > 0 {
                still += 1
            }
            lastValue = v
        }

        @MainActor func stop() -> Result {
            thread?.cancel()
            lock.lock(); defer { lock.unlock() }
            return result
        }
    }
}
#endif
