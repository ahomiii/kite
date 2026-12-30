#if DEBUG
import AppKit
import WebKit

extension WindowRegression {
    static let fullscreen: [RegressionCase] = [
        RegressionCase("1d5c7e57 picture-freezes", "In edge-to-edge full screen the picture froze while the sound went on", engine: .webkit) { t in
            let window = t.window()
            let first = window.model.newTab(url: URL(string: "about:blank?1"))
            guard let page = first.webView else { t.check(false, "a page"); return }
            @MainActor func detects() -> Bool? { page.value(forKey: "windowOcclusionDetectionEnabled") as? Bool }
            page.setValue(true, forKey: "windowOcclusionDetectionEnabled")   // as outside test runs
            let edge = t.cover(window)
            @MainActor func sync(_ here: Bool) { edge.syncWebViewOcclusion(for: window.browserWindow, onActiveSpace: here, pageFullscreenPresenting: false) }
            sync(true)
            t.equal(detects(), false, "on its Space the page is drawn whatever macOS reports")
            sync(false)
            t.equal(detects(), true, "on another Space it may rest")
            sync(true)
            _ = window.model.newTab(url: URL(string: "about:blank?2"))
            t.check(page.window == nil, "another tab is in front")
            t.equal(detects(), true, "a page off the screen may rest")
            window.model.select(first)
            sync(true)
            t.equal(detects(), false, "back in front it is drawn again")
            edge.finish()
            t.equal(detects(), true, "after full screen macOS's reports count again")
        },
        RegressionCase("3b39d79c space-switch-level", "Leaving edge-to-edge full screen's Space showed a wrong animation") { t in
            @MainActor func steps(down onSpace: Bool, active: Bool, other: Bool, waiting: Bool) -> Bool {
                EdgeFullScreen.shouldSuspendCover(onActiveSpace: onSpace, appActive: active, windowIsKey: active, windowIsMain: active,
                                                  keyWindowAboveCover: false, otherAppOnDisplay: other, hasSheet: false, hasModal: false,
                                                  pageFullscreenPresenting: false, awaitingSpaceActivation: waiting)
            }
            t.check(!steps(down: true, active: true, other: false, waiting: false), "in front the window covers the menu bar")
            t.check(!steps(down: false, active: false, other: true, waiting: false), "it goes on covering it while its Space slides away")
            t.check(!steps(down: false, active: true, other: false, waiting: false), "and on another Space")
            t.check(!steps(down: true, active: false, other: true, waiting: true), "and while its Space slides in, before Kite is active")
            t.check(steps(down: true, active: false, other: true, waiting: false), "it steps down for another app's window there")
        },
        RegressionCase("daf5a4b5 black-strip-on-top", "A black strip covered the top of the page in edge-to-edge full screen") { t in
            for layout in [Interface.brave, .arc] {
                t.use(layout)
                let window = t.window()
                _ = window.model.newTab(url: URL(string: "about:blank"))
                let size = NSSize(width: 1512, height: 982)
                let origin = window.browserWindow.frame.origin
                let edge = t.cover(window, size: size)
                let frame = window.browserWindow.frame
                t.check(frame.origin == origin && frame.width == size.width && frame.height >= size.height - 1, "\(layout.title): the window fills the screen", "\(frame)")
                let content = window.browserWindow.contentView
                t.check(content?.frame.size == frame.size && content?.safeAreaInsets.top == 0, "\(layout.title): its content reaches the top")
                t.check(window.chrome.view.frame.size == frame.size, "\(layout.title): so does the interface", "\(window.chrome.view.frame)")
                edge.finish()
            }
        },
        RegressionCase("fefa830a menu-bar-lag", "The menu bar came down late in edge-to-edge full screen") { t in
            let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
            @MainActor func menu(_ y: CGFloat, was: Bool = false) -> Bool {
                EdgeFullScreen.evaluateEdgeState(pointer: NSPoint(x: 700, y: y), screenFrame: screen, topInset: 33, dockEdge: .bottom, dockHold: 120,
                                                 menuTracking: false, wasMenuLatched: was, wasDockLatched: false).menuLatched
            }
            t.check(menu(screen.maxY) && menu(screen.maxY - 1), "the first look with the pointer at the top edge makes way for the menu bar")
            t.check(!menu(screen.maxY - 20), "not before it gets there")
            t.check(menu(screen.maxY - 20, was: true), "while it is down the pointer may be on it")
            t.check(EdgeFullScreen.coverFrame(for: screen).maxY < screen.maxY, "the top edge itself is macOS's, which starts the reveal")
        },
        RegressionCase("d12373ff agent-window-full-screen", "An agent's hidden window could go full screen on the user's display") { t in
            let window = t.window()
            _ = window.model.newTab(url: URL(string: "about:blank"))
            AgentHeadless.place(window)
            let asked = BrowserWindow.backgroundFullScreenRequests
            window.window?.toggleFullScreen(nil)
            t.equal(BrowserWindow.backgroundFullScreenRequests, asked, "the request goes nowhere")
            t.check(window.browserWindow.edgeFullScreen == nil && window.window?.styleMask.contains(.fullScreen) == false, "the window stays as it is")
            t.check(window.window?.collectionBehavior.contains(.fullScreenPrimary) == false, "macOS doesn't offer it a Space")
        },
        RegressionCase("03df3f3d laid-out-before-shown", "A site's full-screen video sat too low at first", engine: .webkit) { t in
            // The player sizes itself in script, a moment after the page got its new size.
            guard let (_, page) = await t.fullscreenPage(t.window(), """
                <!doctype html><title>p</title><style>body{margin:0}#box{background:#000}#pic{position:absolute;background:#0a0}</style>
                <div id=box><div id=pic style="left:20px;top:20px;width:320px;height:180px"></div></div><script>
                window.placed = 0;
                const small = innerWidth;
                addEventListener('resize', () => {
                    if (innerWidth <= small) return;
                    const until = performance.now() + 120; while (performance.now() < until);
                    const h = innerWidth * 9 / 16;
                    pic.style.cssText = `left:0;top:${(innerHeight - h) / 2}px;width:${innerWidth}px;height:${h}px`;
                    placed = Date.now();
                });</script>
                """) else { return }
            var shown: Date?
            PageFullscreen.shared.didSwap = { view, entering, _ in if view === page, entering { shown = Date() } }
            t.afterwards { PageFullscreen.shared.didSwap = nil }
            await t.run(page, "await box.requestFullscreen()")
            guard t.check(await t.until(3) { shown != nil }, "the page comes on screen") else { return }
            var placed = 0.0
            for _ in 0..<40 where placed == 0 { placed = Double(await t.run(page, "return placed")) ?? 0; await t.sleep(0.03) }
            let late = placed / 1000 - (shown?.timeIntervalSince1970 ?? 0)
            t.check(placed > 0 && late <= 0.002, "it is laid out for the screen before it is shown", String(format: "%.0f ms after", late * 1000))
            let off = await t.run(page, "const r = pic.getBoundingClientRect(); return Math.abs(r.top + r.height / 2 - innerHeight / 2) + Math.abs(r.left + r.width / 2 - innerWidth / 2)")
            t.check((Double(off) ?? 99) < 1, "the picture is in the middle", off)
            t.check(page.frame == (page.superview as? FullscreenOverlay)?.contentRect, "the page fills the full-screen window")
        },
        RegressionCase("b4377541 video-at-once", "Full screen on a playing video came late, with an animation", engine: .webkit, timeout: 25) { t in
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Tests/Fullscreen/moving-field.mp4")
            guard let movie = try? Data(contentsOf: file) else { t.check(false, "the test movie"); return }
            let window = t.window()
            guard let (_, page) = await t.fullscreenPage(window, """
                <!doctype html><title>p</title><video id=v muted loop playsinline style="width:480px;height:270px"
                src="data:video/mp4;base64,\(movie.base64EncodedString())"></video>
                """) else { return }
            await t.run(page, "await v.play(); await new Promise(r => v.requestVideoFrameCallback(r))")
            guard t.check(await t.until(4) { PageFullscreenStage.findMainVideo(in: page)?.picture.width ?? 0 > 0 }, "the video plays") else { return }
            let requests = BrowserWindow.backgroundFullScreenRequests
            var hold: Double?, live = false
            PageFullscreen.shared.didSwap = { view, entering, wait in
                guard view === page, entering, hold == nil else { return }
                hold = wait
                let full = view.window as? FullscreenWindow
                live = full?.alphaValue == 1 && full?.contentView?.subviews.contains { ($0 as? PageFullscreenMirrorView)?.hasVideo == true } == true
            }
            t.afterwards { PageFullscreen.shared.didSwap = nil; (NSApp as? KiteApplication)?.testKeyWindow = nil }
            PageFullscreenSelfTest.press("f", 3, in: page)
            guard t.check(await t.until(3) { hold != nil }, "F puts the video on the whole screen") else { return }
            t.equal(hold, 0, "without waiting for the page")
            t.check(live, "the live picture is there from the first moment")
            t.check(!window.browserWindow.styleMask.contains(.fullScreen) && BrowserWindow.backgroundFullScreenRequests == requests, "without a macOS Space and its animation")
            t.check(await t.until(4) { t.views(PageFullscreenMirrorView.self, in: page.window?.contentView).isEmpty }, "then the page itself takes over")
        },
        RegressionCase("62adfeb4 video-in-component", "A clicked video inside a web component was not found for full screen", engine: .webkit) { t in
            let window = t.window()
            guard let (_, page) = await t.fullscreenPage(window, """
                <!doctype html><title>p</title><style>body{margin:0}</style><x-player id=host style="display:block;width:420px;height:240px"></x-player><script>
                host.attachShadow({ mode: 'open' }).innerHTML = '<div><video id=v style="display:block;width:400px;height:225px;background:#333"></video></div>';
                const video = host.shadowRoot.getElementById('v');
                window.settled = 0;
                host.addEventListener('click', () => host.requestFullscreen());
                document.addEventListener('fullscreenchange', () => {
                    if (document.fullscreenElement) { video.style.width = '700px'; return; }
                    video.style.width = '300px'; setTimeout(() => { video.style.width = '400px'; settled = Date.now(); }, 200);   // a player that settles late
                });</script>
                """) else { return }
            PageFullscreenSelfTest.click(page, at: CGPoint(x: 100, y: 100))
            guard t.check(await t.until(3) { page.window is FullscreenWindow }, "a click makes the component full screen") else { return }
            await t.sleep(0.4)
            // Leaving: a picture of the page as it was covers it until the clicked video is back in its place.
            await t.run(page, "document.exitFullscreen()")
            @MainActor func covered() -> Bool { !t.views(PageFullscreenMirrorView.self, in: window.window?.contentView).isEmpty }
            guard t.check(await t.until(3) { covered() }, "the page is covered while it settles"),
                  t.check(await t.until(3) { !covered() }, "and shown again") else { return }
            let shown = Date().timeIntervalSince1970 * 1000
            await t.sleep(0.5)
            let settled = Double(await t.run(page, "return settled")) ?? 0
            t.check(settled > 0 && shown >= settled, "it is shown once the clicked video is back in its place", String(format: "%.0f ms too early", settled - shown))
        },
        RegressionCase("ac3156fa held-f", "Holding F down went in and out of full screen", engine: .webkit, timeout: 25) { t in
            guard let (_, page) = await t.fullscreenPage(t.window(), """
                <!doctype html><title>p</title><video id=v style="width:480px;height:270px;background:#333"></video><script>
                window.changes = 0; document.addEventListener('fullscreenchange', () => changes++);</script>
                """) else { return }
            t.afterwards { (NSApp as? KiteApplication)?.testKeyWindow = nil }
            /// F held for half a second.
            @MainActor func hold() async {
                for step in 0...11 {
                    guard let window = page.window else { return }
                    (NSApp as? KiteApplication)?.testKeyWindow = window
                    guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 3, keyDown: step < 11) else { return }
                    key.flags = []
                    key.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1e9)
                    key.setIntegerValueField(ShortcutSelfTest.Runner.windowNumberField, value: Int64(window.windowNumber))
                    if (1..<11).contains(step) { key.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                    if let event = NSEvent(cgEvent: key) { NSApp.postEvent(event, atStart: false) }
                    await t.sleep(step == 0 ? 0.25 : 0.05)
                }
                await t.sleep(0.35)
            }
            // The site toggles by itself on F too, key repeats included.
            await t.run(page, """
                document.addEventListener('keydown', e => { if (e.key === 'f') document.fullscreenElement ? document.exitFullscreen() : v.requestFullscreen(); });
                """)
            await hold()
            t.check(PageFullscreen.shared.isFullscreen(page), "F goes in and stays in")
            t.equal(await t.run(page, "return changes"), "1", "one change going in")
            await hold()
            t.check(!PageFullscreen.shared.isFullscreen(page), "F goes out and stays out")
            t.equal(await t.run(page, "return changes"), "2", "one change going out")
        },
        RegressionCase("ac3156fa busy-page-keeps-screen", "A busy page was thrown out of full screen", engine: .webkit) { t in
            let window = t.window()
            guard let (_, page) = await t.fullscreenPage(window, "<!doctype html><title>p</title><div id=box>text</div>") else { return }
            var left = false
            PageFullscreen.shared.didSwap = { view, entering, _ in if view === page, !entering { left = true } }
            // Its script gets busy the moment Kite gives it the screen, before it has laid out for it.
            PageFullscreen.shared.frameWindowCreated = { view, _ in
                if view === page { page.evaluateJavaScript("{ const end = performance.now() + 1500; while (performance.now() < end); }", completionHandler: nil) }
            }
            t.afterwards { PageFullscreen.shared.didSwap = nil; PageFullscreen.shared.frameWindowCreated = nil }
            await t.run(page, "await box.requestFullscreen()")
            await t.sleep(0.3)
            t.check(PageFullscreen.shared.isFullscreen(page) && page.window is FullscreenWindow, "it still has the screen")
            t.check(!left, "the browser window never came back in between")
            t.equal(await t.run(page, "return document.fullscreenElement?.id"), "box", "the page knows it")
        },
        RegressionCase("c1dda1a5 no-idle-work", "Full-screen video dropped frames while Kite put idle tabs away", engine: .webkit) { t in
            let window = t.window()
            let port = await t.pages("<!doctype html><title>idle</title>")
            guard let idle = await t.tab("http://localhost:\(port)/", in: window),
                  let (_, page) = await t.fullscreenPage(window, "<!doctype html><title>p</title><div id=box>text</div>") else { return }
            idle.lastActive = Date().addingTimeInterval(-3600)
            await t.run(page, "await box.requestFullscreen()")
            guard t.check(await t.until(3) { PageFullscreen.shared.isActive(in: page) }, "the page is full screen") else { return }
            TabLifecycle.shared.compactIdleTabs(olderThan: 60)
            t.check(!idle.isCompacted, "an idle tab is left alone meanwhile")
            PageFullscreen.shared.exit(in: window.window)
            TabLifecycle.shared.compactIdleTabs(olderThan: 60)
            t.check(idle.isCompacted, "afterwards it is put away")
        },
        RegressionCase("a76cb81c split-pane-keeps-off", "A split pane resized the page that was full screen and moved its video", engine: .webkit) { t in
            for split in [false, true] {
                let window = t.window()
                let what = split ? "split pane" : "page area"
                guard let (tab, page) = await t.fullscreenPage(window, "<!doctype html><title>p</title><div id=box>text</div>") else { return }
                if split {
                    let partner = window.model.newTab(url: URL(string: "about:blank"), select: false)
                    window.splits.makeSplit(tab, partner, focus: tab)
                    guard t.check(await t.until(2) { page.superview is SplitPane }, "the page is in a pane") else { return }
                }
                let home = page.superview
                await t.run(page, "await box.requestFullscreen()")
                guard t.check(await t.until(3) { (page.window as? FullscreenWindow)?.alphaValue == 1 }, "the page is full screen") else { return }
                let frame = page.frame
                for view in [home, window.webContainer] {
                    view?.setFrameSize(NSSize(width: (view?.frame.width ?? 0) - 40, height: (view?.frame.height ?? 0) - 30))
                    view?.needsLayout = true
                    view?.layoutSubtreeIfNeeded()
                }
                t.equal(page.frame, frame, "laying out the \(what) leaves the page alone")
                PageFullscreen.shared.exit(in: window.window)
            }
        },
    ]
}

extension RegressionTest {
    /// A tab of `window` showing `html`, with the keyboard.
    func fullscreenPage(_ window: BrowserWindowController, _ html: String) async -> (Tab, WKWebView)? {
        let port = await pages(html)
        guard let tab = await tab("http://127.0.0.1:\(port)/", in: window), let page = tab.webView else { return nil }
        window.window?.makeFirstResponder(page)
        await sleep(0.1)
        return (tab, page)
    }
}
#endif
