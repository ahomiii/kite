#if DEBUG
import AppKit
import WebKit

@MainActor
enum PageFullscreenSelfTest {
    /// A keystroke like the window server's (CGEvent-made: NSEvent.keyEvent's plain F would
    /// match the menu's fn F; with a timestamp, as pages compare them), posted to Kite's
    /// queue for the page's window.
    static func press(_ chars: String, _ code: UInt16, in webView: WKWebView, from source: NSWindow? = nil) {
        guard let window = source ?? webView.window else { return }
        (NSApp as? KiteApplication)?.testKeyWindow = window
        for down in [true, false] {
            guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            cg.flags = []
            cg.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1e9)
            cg.setIntegerValueField(ShortcutSelfTest.Runner.windowNumberField, value: Int64(window.windowNumber))
            if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
        }
    }

    /// A click at `point` (page CSS pixels from its top left), handed to the page's window.
    static func click(_ webView: WKWebView, at point: CGPoint) {
        guard let window = webView.window else { return }
        let zoom = webView.pageZoom
        let inView = NSPoint(x: point.x * zoom, y: webView.isFlipped ? point.y * zoom : webView.bounds.height - point.y * zoom)
        let location = webView.convert(inView, to: nil)
        // Straight to the web view: a background window never becomes key, and AppKit gives a
        // non-key window's click to nobody.
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { continue }
            switch type {
            case .mouseMoved: webView.mouseMoved(with: event)
            case .leftMouseDown: webView.mouseDown(with: event)
            default: webView.mouseUp(with: event)
            }
        }
    }

    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteFullscreenSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            if let raw = LaunchArguments.string("KiteFullscreenSiteProbe"), let url = URL(string: raw), url.scheme == "https" {
                await PageFullscreenSiteProbe.run(app, url: url)
                return
            }
            if let raw = LaunchArguments.string("KiteFullscreenKeyProbe"), let url = URL(string: raw) {
                await PageFullscreenKeyProbe.run(app, url: url)
                return
            }
            let runner = Runner()
            await runner.run(app)
            print("FULLSCREEN SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ label: String) {
            if ok { passed += 1 } else { failed += 1 }
            print("  \(ok ? "ok" : "FAIL") \(label)")
            fflush(stdout)
        }

        func sleep(_ milliseconds: UInt64) async { try? await Task.sleep(nanoseconds: milliseconds * 1_000_000) }

        func js(_ page: WKWebView, _ body: String, frame: WKFrameInfo? = nil) async -> String {
            do { return "\(try await page.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: .page) ?? "nil")" }
            catch { return "error: \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error.localizedDescription)" }
        }

        func wait(_ predicate: () -> Bool) async -> Bool {
            let end = CACurrentMediaTime() + 2
            while !predicate() && CACurrentMediaTime() < end { await sleep(10) }
            return predicate()
        }

        func run(_ app: AppDelegate) async {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fullscreen/player.html")
            guard let markup = try? String(contentsOf: file),
                  let movie = try? Data(contentsOf: file.deletingLastPathComponent().appendingPathComponent("moving-field.mp4")) else {
                check(false, "load local player fixture"); return
            }
            let html = markup.replacingOccurrences(of: "'moving-field.mp4'", with: "'data:video/mp4;base64," + movie.base64EncodedString() + "'")
            let previous = Preferences.shared.interface
            defer { Preferences.shared.interface = previous }
            for layout in [Interface.brave, .arc] {
                Preferences.shared.interface = layout
                let controller = app.openWindow(model: BrowserModel(isPrivate: false))
                let tab = controller.model.newTab(url: URL(string: "about:blank"))
                controller.showSelectedTab()
                let page = tab.makeWebView()
                WebKitPrivate.setPageMuted(page, true)
                guard let window = controller.window, let mainScreen = NSScreen.main else { check(false, "no test window"); return }
                let full = mainScreen.frame.size
                let contentRect = PageFullscreen.contentFrame(for: mainScreen.frame, screen: mainScreen.frame, safeAreaInsets: mainScreen.safeAreaInsets)
                let viewportSize = contentRect.size
                let fullViewportTopLeft = CGRect(x: contentRect.minX, y: full.height - contentRect.maxY,
                                                 width: contentRect.width, height: contentRect.height)
                // Keep the off-screen reference stationary if the operator switches Spaces.
                window.collectionBehavior = [.stationary, .canJoinAllSpaces, .ignoresCycle]
                let inline = CGSize(width: min(1280, floor(full.width*0.85)), height: min(820, floor(full.height*0.85)))
                window.setFrame(CGRect(origin: AgentHeadless.offscreenOrigin, size: inline), display: true)
                for mode in ["netflix", "youtube", "theater"] {
                    let name = "\(layout.rawValue) \(mode)"
                    page.loadHTMLString(html, baseURL: URL(string: "https://kite.test/player?layout=\(mode)"))
                    let loadDeadline = CACurrentMediaTime() + 15
                    while CACurrentMediaTime() < loadDeadline {
                        if await js(page, "return document.readyState==='complete' && document.body.className===" + String(reflecting: mode) + " && !!document.querySelector('video')") == "1" { break }
                        await sleep(50)
                    }
                    window.makeFirstResponder(page)
                    let size = window.frame.size, parent = page.superview
                    let box = await js(page, "const r=v.getBoundingClientRect();return [r.x,r.y,r.width,r.height].join(',')")
                        .split(separator: ",").compactMap { Double($0) }
                    guard box.count == 4 else { check(false, "\(name) inline geometry"); continue }
                    let bounds = page.convert(page.bounds, to: nil), z = page.pageZoom
                    let rect = CGRect(x: bounds.minX + box[0]*z, y: size.height - bounds.maxY + box[1]*z,
                                      width: box[2]*z, height: box[3]*z)
                    for key in ["f", "button"] {
                        let recorder = PageFullscreenFrames(window: window, inlineSize: size, inlineVideo: rect, fullSize: full, fullViewport: fullViewportTopLeft, name: name + "-" + key)
                        PageFullscreen.shared.frameWindowCreated = { observed, host in
                            if observed === page { recorder.select(host) }
                        }
                        check(await recorder.waitForInlinePicture(), "\(name) \(key) inline reference is presented before input")
                        recorder.start()
                        await sleep(70)
                        let t = CACurrentMediaTime()
                        recorder.markInput(entering: true)
                        if key == "f" { press("f", 3, in: page) }
                        else {
                            let point = await js(page, "const r=toggle.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2].join(',')")
                                .split(separator: ",").compactMap { Double($0) }
                            if point.count == 2 { click(page, at: CGPoint(x: point[0], y: point[1])) }
                        }
                        let entered = await wait { PageFullscreen.shared.isFullscreen(page) }
                        check(entered, "\(name) \(key) enters in \(Int((CACurrentMediaTime()-t)*1000)) ms")
                        await sleep(160)
                        let geometry = await js(page, """
                            const r=v.getBoundingClientRect();
                            return [!!document.fullscreenElement, r.x, r.y, r.width, r.height, changesTrusted].join(',')
                            """)
                        check(geometry == "true,0,0,\(Int(viewportSize.width)),\(Int(viewportSize.height)),true",
                              "\(name) centered fullscreen viewport \(geometry)")
                        check((page.window as? FullscreenWindow)?.owner === controller && page.frame == contentRect, "\(name) own display-sized presentation window below display cutout")
                        recorder.markInput(entering: false)
                        if key == "f" { press("f", 3, in: page) }
                        else { press("\u{1b}", 53, in: page) }
                        check(await wait { !PageFullscreen.shared.isFullscreen(page) }, "\(name) \(key == "f" ? "F" : "Escape") exits")
                        await sleep(200)
                        let (valid, report) = recorder.stop()
                        PageFullscreen.shared.frameWindowCreated = nil
                        check(valid, "\(name) \(key) raster geometry within 1 pt across enter and exit. \(report)")
                        check(window.frame.size == size && page.superview === parent, "\(name) inline parent and frame restored")
                        let responder = window.firstResponder as? NSView
                        check(responder === page || responder?.isDescendant(of: page) == true, "\(name) page retains keyboard focus")
                    }
                    let started = await js(page, "try { await startMovie(); return 'playing' } catch(e) { return e.name + ' ' + e.message }")
                    check(started == "playing", "\(name) silent H.264 playback starts (\(started))")
                    await sleep(120)
                    let movieRecorder = PageFullscreenFrames(window: window, inlineSize: size, inlineVideo: rect,
                                                            fullSize: full, fullViewport: fullViewportTopLeft, name: name + "-movie")
                    let canCaptureMovie = await movieRecorder.canReadInlineMovie()
                    if canCaptureMovie {
                        PageFullscreen.shared.frameWindowCreated = { observed, host in
                            if observed === page { movieRecorder.select(host) }
                        }
                        movieRecorder.start(); movieRecorder.markInput(entering: true)
                    }
                    let ready = await js(page, """
                        const start = v.currentTime;
                        const probe = document.createElement('canvas');
                        probe.width = 160; probe.height = 18;
                        const g = probe.getContext('2d',{willReadFrequently:true});
                        const inline = [\(box[0]),\(box[1]),\(box[2]),\(box[3])];
                        const screen = [0,0,\(viewportSize.width/z),\(viewportSize.height/z)];
                        let frames=0, wrongColor=0, nonmonotonic=0, wrongGeometry=0, last=-1, id;
                        const positions = new Set();
                        const verify = (_,m) => {
                            g.drawImage(v, 0,0,160,18);
                            const p=g.getImageData(0,0,160,18).data;
                            const r=v.getBoundingClientRect(), actual=[r.x,r.y,r.width,r.height];
                            if (![inline,screen].some(a=>a.every((n,i)=>Math.abs(n-actual[i])<=1))) wrongGeometry++;
                            for(let x=0;x<160;x++) if(p[(9*160+x)*4+1]<190) {positions.add(x);break;}
                            for(let i=0;i<p.length;i+=4) if(p[i+1]<Math.max(p[i],p[i+2])+50) {wrongColor++;break;}
                            if(m.mediaTime<=last) nonmonotonic++;
                            last=m.mediaTime; frames++;
                            id=v.requestVideoFrameCallback(verify);
                        };
                        id=v.requestVideoFrameCallback(verify);
                        window.waitMovieFrames = async () => {
                            const target=frames+3, end=performance.now()+2400;
                            while(frames<target && performance.now()<end) await new Promise(r=>setTimeout(r,20));
                            return frames>=target;
                        };
                        window.readMovieProbe = () => {
                            v.cancelVideoFrameCallback(id);
                            return [!v.paused,start<window.movieMiddle,window.movieMiddle<v.currentTime,v.videoWidth,v.videoHeight,frames,wrongColor,nonmonotonic,wrongGeometry,positions.size].join(',');
                        };
                        return await waitMovieFrames()
                        """)
                    func startHostedProbe(entering: Bool) -> HostedVideoProbe {
                        let probe = HostedVideoProbe(page: page, aspect: 16.0/9)
                        PageFullscreen.shared.didSwap = { observed, direction, hold in
                            if observed === page && direction == entering { probe.didSwap(hold) }
                        }
                        probe.start()
                        return probe
                    }
                    let hostedEnter = startHostedProbe(entering: true)
                    let playback = await js(page, "await togglePage(); const ok=await waitMovieFrames(); window.movieMiddle=v.currentTime; return ok")
                    await sleep(100)
                    let fullPicture = HostedVideoProbe.fit(16.0/9, in: CGRect(origin: .zero, size: viewportSize))
                    check(hostedEnter.stop(expected: fullPicture, label: name + " enter"), "\(name) hosted H.264 geometry after entry")
                    let hostedExit = startHostedProbe(entering: false)
                    if canCaptureMovie { movieRecorder.markInput(entering: false) }
                    _ = await js(page, "await document.exitFullscreen()")
                    let counts = await js(page, "await waitMovieFrames(); return readMovieProbe()")
                    await sleep(100)
                    let inlinePicture = CGRect(x: box[0]*z, y: box[1]*z, width: box[2]*z, height: box[3]*z)
                    check(hostedExit.stop(expected: inlinePicture, label: name + " exit"), "\(name) hosted H.264 geometry after exit")
                    PageFullscreen.shared.didSwap = nil
                    let results = counts.components(separatedBy: ",")
                    if canCaptureMovie {
                        let (valid, report) = movieRecorder.stop()
                        PageFullscreen.shared.frameWindowCreated = nil
                        check(valid, "\(name) live H.264 window pixels. \(report)")
                    } else {
                        print("  \(name) the off-screen backing store did not supply moving H.264 pixels")
                    }
                    check(ready == "1" && playback == "1" && results.count == 10 && results.prefix(5).joined(separator: ",") == "true,true,true,640,360"
                          && (Int(results[5]) ?? 0) >= 3 && Array(results[6...8]) == ["0","0","0"]
                          && (Int(results[9]) ?? 0) >= 3,
                          "\(name) decoded frame pixels, timestamps, continuity and dimensions (\(counts))")
                    if mode == "netflix" {
                        press("f", 3, in: page)
                        _ = await wait { (page.window as? FullscreenWindow)?.alphaValue == 1 }
                        press(" ", 49, in: page)
                        await sleep(100)
                        check(await js(page, "return v.paused") == "1", "\(name) first Space pauses after entry")
                        press("f", 3, in: page)
                        _ = await wait { page.window === window }
                        await sleep(100)
                        press(" ", 49, in: page)
                        await sleep(100)
                        check(await js(page, "return !v.paused") == "1", "\(name) first Space resumes after exit")
                        // Instant Esc exit and rapid F-F reversal on live H.264 with zero lingering stage.
                        press("f", 3, in: page)
                        _ = await wait { (page.window as? FullscreenWindow)?.alphaValue == 1 }
                        await sleep(80)
                        let escProbe = startHostedProbe(entering: false)
                        press("\u{1b}", 53, in: page)
                        _ = await wait { page.window === window }
                        await sleep(160)
                        PageFullscreen.shared.didSwap = nil
                        check(escProbe.stop(expected: inlinePicture, label: name + " esc-exit"), "\(name) instant Esc exit hosted H.264 geometry")
                        let noEscMirror = await wait { !(page.superview?.subviews.contains(where: { $0 is PageFullscreenMirrorView }) ?? false) }
                        check(noEscMirror, "\(name) exit mirror view hands off cleanly after Esc")
                        // Instant F exit matches Esc (0 ms visual mirror swap, clean handoff).
                        press("f", 3, in: page)
                        _ = await wait { (page.window as? FullscreenWindow)?.alphaValue == 1 }
                        await sleep(80)
                        var fExitHold: CFTimeInterval = -1
                        let fProbe = startHostedProbe(entering: false)
                        let prevSwap = PageFullscreen.shared.didSwap
                        PageFullscreen.shared.didSwap = { observed, entering, hold in
                            if observed === page && !entering { fExitHold = hold }
                            prevSwap?(observed, entering, hold)
                        }
                        press("f", 3, in: page)
                        _ = await wait { page.window === window }
                        await sleep(160)
                        PageFullscreen.shared.didSwap = nil
                        check(fExitHold == 0 && fProbe.stop(expected: inlinePicture, label: name + " f-exit"),
                              "\(name) instant F exit uses 0 ms mirror stage (hold=\(fExitHold))")
                        let noFMirror = await wait { !(page.superview?.subviews.contains(where: { $0 is PageFullscreenMirrorView }) ?? false) }
                        check(noFMirror, "\(name) exit mirror view hands off cleanly after F")
                        press("f", 3, in: page)
                        await sleep(15)
                        press("f", 3, in: page)
                        await sleep(300)
                        let noRapidMirror = await wait { !(page.superview?.subviews.contains(where: { $0 is PageFullscreenMirrorView }) ?? false) }
                        check(!PageFullscreen.shared.isFullscreen(page) && page.window === window && noRapidMirror,
                              "\(name) rapid F-F on live H.264 restores inline cleanly")
                    }
                    await jsDiscard(page, "v.pause(); v.removeAttribute('src'); v.load();")
                }
                await behaviors(controller, page)
                if layout == .arc { await multipleWindows(app, controller, page) }
                window.close()
            }
        }

        func multipleWindows(_ app: AppDelegate, _ first: BrowserWindowController, _ firstPage: WKWebView) async {
            let second = app.openWindow(model: BrowserModel(isPrivate: true))
            let tab = second.model.newTab(url: URL(string: "about:blank"))
            second.showSelectedTab()
            let other = tab.makeWebView()
            WebKitPrivate.setPageMuted(other, true)
            other.loadHTMLString("<main>second window</main>", baseURL: URL(string: "https://kite.test/second"))
            await sleep(300)
            _ = await js(firstPage, "await document.body.requestFullscreen()")
            await sleep(120)
            _ = await js(other, "await document.body.requestFullscreen()")
            await sleep(120)
            let shared = PageFullscreen.shared
            check(shared.isFullscreen(firstPage) && shared.isFullscreen(other) && other.window !== firstPage.window,
                  "two windows hold independent fullscreen sessions")
            second.window?.close()
            check(shared.isFullscreen(firstPage) && !shared.isFullscreen(other), "closing one window preserves the other session")
            first.window?.toggleFullScreen(nil)
            check(await wait { !shared.isFullscreen(firstPage) }, "system fullscreen command exits the page session")
        }

        func jsDiscard(_ page: WKWebView, _ body: String) async { _ = await js(page, body) }

        func behaviors(_ controller: BrowserWindowController, _ page: WKWebView) async {
            let shared = PageFullscreen.shared
            page.loadHTMLString("""
                <div id=box>non-video</div><input id=edit><video id=v muted style="width:384px;height:216px;object-position:top left;object-fit:cover"></video>
                <iframe id=f allowfullscreen srcdoc="<button>frame</button>"></iframe>
                <iframe id=blocked allow="fullscreen 'none'" srcdoc="<div>blocked</div>"></iframe>
                """, baseURL: URL(string: "https://kite.test/plain"))
            await sleep(350)
            controller.window?.makeFirstResponder(page)
            let native = await js(page, """
                await box.requestFullscreen();
                return [box.matches(':fullscreen'),document.fullscreenElement===box,
                        Element.prototype.requestFullscreen.toString().includes('[native code]')].join(',')
                """)
            check(native == "true,true,true", "native non-video fullscreen, pseudo-class and function identity")
            shared.exit(in: controller.window)
            await sleep(160)
            _ = await js(page, "edit.focus()")
            press("f", 3, in: page)
            await sleep(120)
            check(await js(page, "return edit.value") == "f" && !shared.isFullscreen(page), "F in an input types")
            _ = await js(page, "edit.blur()")
            press("f", 3, in: page)
            check(await wait { shared.isFullscreen(page) }, "fallback F fullscreens a plain video")
            let fit = await js(page, "const s=getComputedStyle(v); return s.objectFit+' '+s.objectPosition")
            check(fit == "contain 50% 50%", "fullscreen video centers the complete picture (\(fit))")
            press("f", 3, in: page)
            check(await wait { !shared.isFullscreen(page) }, "fallback F exits a plain video")
            await sleep(120)
            let spaceScreen = CGRect(x: -1512, y: 100, width: 1512, height: 982)
            let notchInsets = NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0)
            for width in [1512, 753] {
                let owner = CGRect(x: -1512, y: 100, width: width, height: 945)
                check(PageFullscreen.presentationFrame(owner: owner, screen: spaceScreen, inFullscreenSpace: true, safeAreaInsets: notchInsets) == owner,
                      "native fullscreen surface fits the notched Space or its tile (\(width) pt)")
            }
            let edgeCover = EdgeFullScreen.coverFrame(for: spaceScreen)
            let edgeExpected = CGRect(x: -1512, y: 100, width: 1512, height: 950)
            let edgePres = PageFullscreen.presentationFrame(owner: edgeCover, screen: spaceScreen, inFullscreenSpace: true, safeAreaInsets: notchInsets)
            check(edgePres == edgeExpected
                  && PageFullscreen.contentFrame(for: edgePres, screen: spaceScreen, safeAreaInsets: notchInsets) == CGRect(x: 0, y: 0, width: 1512, height: 950),
                  "edge-to-edge full screen clamps page fullscreen below the notch bar (\(edgePres))")
            let windowedPres = PageFullscreen.presentationFrame(owner: CGRect(x: -1400, y: 140, width: 1000, height: 700), screen: spaceScreen, inFullscreenSpace: false, safeAreaInsets: notchInsets)
            check(windowedPres == spaceScreen
                  && PageFullscreen.contentFrame(for: windowedPres, screen: spaceScreen, safeAreaInsets: notchInsets) == CGRect(x: 0, y: 0, width: 1512, height: 950),
                  "windowed fullscreen keeps black ears while keeping page content below the notch")
            let flatScreen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            check(PageFullscreen.presentationFrame(owner: flatScreen, screen: flatScreen, inFullscreenSpace: true, safeAreaInsets: NSEdgeInsets()) == flatScreen
                  && PageFullscreen.contentFrame(for: flatScreen, screen: flatScreen, safeAreaInsets: NSEdgeInsets()) == flatScreen,
                  "notchless display uses the full screen height")
            _ = await js(page, """
                window.rolePlayer=document.createElement('section');
                rolePlayer.setAttribute('style','position:relative;width:384px;height:216px');
                v.before(rolePlayer);rolePlayer.append(v);v.style.cssText='width:100%;height:100%';
                rolePlayer.insertAdjacentHTML('beforeend','<span id="subtitles" style="position:absolute;bottom:0;left:0">captions</span>');
                window.fUps=0;addEventListener('keyup', e=>{if(e.key==='f')fUps++});
                window.originalStyle=rolePlayer.getAttribute('style');
                """)
            press("f", 3, in: page)
            check(await wait { shared.isFullscreen(page) }, "fallback F enters the responsive player")
            await sleep(100)
            let captions = await js(page, "return document.fullscreenElement===rolePlayer && rolePlayer.contains(subtitles) && rolePlayer.getAttribute('style')===originalStyle")
            check(captions == "1", "fallback keeps DOM captions and restores the player's exact inline style")
            let keyups = await js(page, "return fUps")
            press("f", 3, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            await sleep(160)
            check(await js(page, "return fUps") == keyups, "site keyup handler cannot reenter after F exits")

            press("f", 3, in: page)
            press("f", 3, in: page)
            await sleep(600)
            let clear = await js(page, "return !document.fullscreenElement")
            check(!shared.isFullscreen(page) && clear == "1" && page.window === controller.window, "two quick F presses leave the browser inline")
            if shared.isFullscreen(page) { shared.exit(in: controller.window); await sleep(150) }

            press("f", 3, in: page)
            _ = await wait { shared.isFullscreen(page) }
            await sleep(100)
            let previousHost = page.window
            var inlineReveals = 0
            shared.didSwap = { observed, entering, _ in if observed === page && !entering { inlineReveals += 1 } }
            shared.deferExitPaintForTesting = true
            press("f", 3, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            press("f", 3, in: page, from: previousHost)
            _ = await wait { shared.isFullscreen(page) }
            await sleep(100)
            shared.deferExitPaintForTesting = false
            shared.didSwap = nil
            check(shared.isFullscreen(page) && page.window === previousHost && inlineReveals == 0,
                  "F during a pending exit reuses the visible window without revealing inline")
            _ = await js(page, "rolePlayer.remove()")
            check(await wait { !shared.isFullscreen(page) }, "removing the fullscreen element returns the page")
            await sleep(120)
            _ = await js(page, "const vid = rolePlayer.querySelector('video'); if (vid) document.body.append(vid)")
            // 1. JS-sized custom player (e.g. YouTube: inline pixel <video> with !controls inside a
            // controls-bearing player container wrapped by same-sized page shells): fallback F must
            // fullscreen the player container, never raw <video> (which triggers native Apple controls).
            _ = await js(page, """
                window.outerShell = document.createElement('div');
                outerShell.id = 'outerShell';
                outerShell.style.cssText = 'position:relative;width:384px;height:216px';
                window.jsPlayer = document.createElement('div');
                jsPlayer.id = 'jsPlayer';
                jsPlayer.style.cssText = 'position:relative;width:384px;height:216px';
                const vWrap = document.createElement('div');
                vWrap.style.cssText = 'position:relative;width:384px;height:0;overflow:visible';
                v.controls = false;
                v.style.cssText = 'position:absolute;top:0;left:0;width:384px;height:216px;display:block';
                vWrap.append(v);
                jsPlayer.append(vWrap);
                jsPlayer.insertAdjacentHTML('beforeend', '<div class="bar" style="position:absolute;left:0;right:0;bottom:0"><button>Play</button><div role="slider"></div></div>');
                outerShell.append(jsPlayer);
                document.body.append(outerShell);
                """)
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            check(await wait { shared.isFullscreen(page) }, "fallback F enters JS-sized custom player")
            await sleep(100)
            let jsTarget = await js(page, "return document.fullscreenElement?.id || document.fullscreenElement?.localName || ''")
            check(jsTarget == "jsPlayer", "fallback F keeps JS-sized custom player controls instead of raw video (\(jsTarget))")
            press("f", 3, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            await sleep(120)

            // 2. Letterboxed custom player (21:9 video centered in a 16:9 player container).
            _ = await js(page, """
                jsPlayer.style.cssText = 'position:relative;width:384px;height:216px;display:flex;align-items:center;justify-content:center';
                v.parentElement.style.cssText = 'width:384px;height:160px';
                v.style.cssText = 'width:384px;height:160px;display:block';
                """)
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            check(await wait { shared.isFullscreen(page) }, "fallback F enters letterboxed custom player")
            await sleep(100)
            let lbTarget = await js(page, "return document.fullscreenElement?.id || document.fullscreenElement?.localName || ''")
            check(lbTarget == "jsPlayer", "fallback F keeps letterboxed player container instead of raw video (\(lbTarget))")
            press("f", 3, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            await sleep(120)

            // 3. Site handles F in keydown WITHOUT calling e.preventDefault(): fallback F must not
            // race or override the site's chosen fullscreen container.
            _ = await js(page, """
                window.noPreventHandler = e => {
                    if (e.key.toLowerCase() === 'f' && !document.fullscreenElement) {
                        outerShell.requestFullscreen();
                    }
                };
                document.addEventListener('keydown', window.noPreventHandler);
                """)
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            check(await wait { shared.isFullscreen(page) }, "site F without preventDefault enters fullscreen")
            await sleep(150)
            let siteTarget = await js(page, "return document.fullscreenElement?.id || document.fullscreenElement?.localName || ''")
            check(siteTarget == "outerShell", "fallback F does not race a site F handler that omits preventDefault (\(siteTarget))")
            press("f", 3, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            await sleep(120)
            _ = await js(page, """
                document.removeEventListener('keydown', window.noPreventHandler);
                document.body.append(v);
                v.style.cssText = 'width:384px;height:216px;object-position:top left;object-fit:cover';
                outerShell.remove();
                """)
            let ready = await js(page, """
                const frame=document.createElement('iframe');
                frame.id='embed'; frame.allowFullscreen=true; frame.sandbox='allow-scripts';
                frame.style.cssText='position:fixed;left:0;top:0;width:280px;height:140px;border:0;z-index:10';
                frame.srcdoc='<video id=film muted></video><button style="position:fixed;inset:0" onclick="film.requestFullscreen()">Enter fullscreen</button>';
                const ready=new Promise(r=>frame.onload=r); document.body.append(frame); await ready; return 'loaded';
                """)
            check(ready == "loaded", "load opaque-origin video embed")
            click(page, at: CGPoint(x: 60, y: 30))
            check(await wait { shared.isFullscreen(page) }, "embedded video button enters fullscreen")
            await sleep(100)
            check(await js(page, "return document.fullscreenElement?.id") == "embed", "embedding document tracks the native iframe")
            press("\u{1b}", 53, in: page)
            _ = await wait { !shared.isFullscreen(page) }
            await sleep(100)
            // F from outside the frame puts the embed on the screen and the focus in it; F there leaves again.
            _ = await js(page, "window.hiddenVideos = [...document.querySelectorAll('video')]; hiddenVideos.forEach(v => v.style.display = 'none'); document.body.tabIndex = 0; document.body.focus()")
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            let embedded = await wait { shared.isFullscreen(page) }
            await sleep(700)
            let focused = await js(page, "return document.activeElement?.localName")
            check(embedded && focused == "iframe", "F fullscreens an unfocused embed (focus \(focused))")
            press("f", 3, in: page)
            check(await wait { !shared.isFullscreen(page) }, "F leaves with the focus inside the embed")
            if shared.isFullscreen(page) { shared.exit(in: controller.window) }
            await sleep(150)
            _ = await js(page, "hiddenVideos.forEach(v => v.style.display = 'block')")
            _ = await js(page, "document.getElementById('embed')?.remove()")
            let allowed = await js(page, "const d=f.contentDocument; await d.body.requestFullscreen(); return document.fullscreenElement===f && d.fullscreenElement===d.body")
            check(allowed == "1", "allowed child fullscreen propagates natively (\(allowed))")
            _ = await js(page, "await document.exitFullscreen()")
            await sleep(150)
            let blocked = await js(page, "const d=blocked.contentDocument; try { await d.body.requestFullscreen(); return 'allowed' } catch(e) { return d.fullscreenEnabled }")
            check(blocked == "0" && !shared.isFullscreen(page), "iframe permissions policy rejects request")
            // A busy page (a loaded Mac, a heavy site) that lays out for the screen long after it asked.
            _ = await js(page, "box.requestFullscreen(); const end = performance.now() + 1300; while (performance.now() < end); return 1")
            await sleep(1500)
            check(shared.isFullscreen(page) && page.window is FullscreenWindow, "a page busy for 1.3 s still gets the screen")
            let kept = await js(page, "return document.fullscreenElement?.id")
            check(kept == "box", "…and knows it (\(kept))")
            press("f", 3, in: page)
            check(await wait { !shared.isFullscreen(page) }, "…and F leaves it")
            await sleep(150)
            // The keyboard focus is in a reply box behind the player.
            _ = await js(page, "window.reply = document.createElement('div'); reply.contentEditable = 'true'; document.body.append(reply); reply.focus(); await box.requestFullscreen()")
            await sleep(200)
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            check(await wait { !shared.isFullscreen(page) }, "F leaves with the focus in a text field the player covers")
            let typed = await js(page, "return reply.textContent")
            check(typed == "", "…and isn't typed there (\(typed))")
            await sleep(150)
            // A comment box that belongs to the player is typed into.
            _ = await js(page, "box.append(reply); await box.requestFullscreen(); reply.focus()")
            await sleep(200)
            press("f", 3, in: page)
            await sleep(250)
            check(shared.isFullscreen(page), "F in the player's own text field stays in fullscreen")
            _ = await js(page, "await document.exitFullscreen(); reply.remove()")
            await sleep(200)
            // A site that toggles by itself when the key is pressed, repeats or comes up.
            for type in ["keydown", "keypress", "keyup"] {
                _ = await js(page, "window.own = e => { if (e.key === 'f') { document.fullscreenElement ? document.exitFullscreen() : box.requestFullscreen(); } }; document.addEventListener('\(type)', own)")
                controller.window?.makeFirstResponder(page)
                press("f", 3, in: page)
                _ = await wait { shared.isFullscreen(page) }
                await sleep(400)
                check(shared.isFullscreen(page), "a site with its own F on \(type): F enters and stays in")
                press("f", 3, in: page)
                _ = await wait { !shared.isFullscreen(page) }
                await sleep(400)
                let out = await js(page, "return !document.fullscreenElement")
                check(!shared.isFullscreen(page) && out == "1", "a site with its own F on \(type): F leaves and stays out")
                _ = await js(page, "document.removeEventListener('\(type)', own)")
                if shared.isFullscreen(page) { shared.exit(in: controller.window); await sleep(200) }
            }
            // A game keeps its F.
            _ = await js(page, """
                window.game = document.createElement('canvas'); game.style.cssText = 'width:100%;height:100%'; game.tabIndex = 0;
                document.body.append(game); window.gameKeys = 0; game.addEventListener('keydown', e => { if (e.key === 'f') gameKeys++ });
                await game.requestFullscreen(); game.focus()
                """)
            await sleep(350)
            press("f", 3, in: page)
            await sleep(300)
            let keys = await js(page, "return gameKeys")
            check(shared.isFullscreen(page) && keys == "1", "a fullscreen game keeps its F key (\(keys))")
            _ = await js(page, "await document.exitFullscreen(); game.remove()")
            await sleep(200)
            _ = await js(page, "await box.requestFullscreen()")
            let other = controller.model.newTab(url: URL(string: "about:blank"))
            check(!shared.isFullscreen(page), "switching tabs restores the browser")
            controller.model.close(other)
            guard let original = controller.model.selectedTab else { return }
            let partner = controller.model.newTab(url: URL(string: "about:blank"), select: false)
            controller.splits.makeSplit(original, partner, focus: original)
            await sleep(250)
            let pane = page.superview, paneFrame = page.frame
            _ = await js(page, "await box.requestFullscreen()")
            await sleep(100)
            _ = await js(page, "await document.exitFullscreen()")
            await sleep(200)
            check(page.superview === pane && page.frame == paneFrame && controller.splits.visible != nil,
                  "split pane and split geometry restored")
            controller.splits.endAll()
            controller.model.close(partner)
            let old = UserDefaults.standard.object(forKey: PageFullscreen.fKeyDefault)
            UserDefaults.standard.set(false, forKey: PageFullscreen.fKeyDefault)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            await sleep(80)
            controller.window?.makeFirstResponder(page)
            press("f", 3, in: page)
            await sleep(120)
            check(!shared.isFullscreen(page), "disabled fallback F leaves the page inline")
            UserDefaults.standard.set(old, forKey: PageFullscreen.fKeyDefault)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }
}
#endif
