#if DEBUG
import AppKit
import WebKit

/// Debug-only frame probe: a display link on the window's view (NSView.displayLink,
/// macOS 14) whose callbacks run on the main thread. A gap between two callbacks
/// longer than one refresh period means the main thread missed a frame (it was
/// busy: layout, a synchronous web-view call, an NSAnimation step…). Core
/// Animation renders committed animations out of process, so the main-thread
/// misses this counts are what makes an animation start late or stutter when it
/// is driven from the main thread. Runs only while a measurement runs.
@MainActor
final class FrameProbe: NSObject {
    struct Result {
        var frames = 0
        var dropped = 0
        var stalls = 0          // gaps over 50 ms
        var worst: Double = 0   // ms
        var hz: Double = 0
        /// First frame after `mark()`: input → on screen (main thread side), ms.
        var latency: Double = -1
    }

    private var link: AnyObject?   // CADisplayLink (macOS 14)
    private var last: CFTimeInterval = 0
    private var result = Result()
    private var markedAt: CFTimeInterval = 0

    /// The input happened now: the next frame's time gives the latency.
    func mark() { markedAt = CACurrentMediaTime() }

    func start(on view: NSView) {
        guard #available(macOS 14, *) else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ object: AnyObject) {
        guard #available(macOS 14, *), let link = object as? CADisplayLink else { return }
        if markedAt > 0, result.latency < 0 {
            // The frame being prepared now shows what the input changed.
            result.latency = (link.targetTimestamp - markedAt) * 1000
        }
        let now = link.timestamp
        let period = link.targetTimestamp - link.timestamp
        if period > 0 { result.hz = max(result.hz, (1 / period).rounded()) }
        if last > 0, period > 0 {
            let gap = now - last
            result.frames += 1
            let missed = Int((gap / period).rounded()) - 1
            if missed > 0 { result.dropped += missed }
            if gap > 0.05 { result.stalls += 1 }
            result.worst = max(result.worst, gap * 1000)
        }
        last = now
    }

    func stop() -> Result {
        if #available(macOS 14, *) { (link as? CADisplayLink)?.invalidate() }
        link = nil
        return result
    }
}

/// `Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteMotionSelfTest YES`
/// Drives the shared animations (command bar, ⌃Tab switcher, Peek, split view,
/// find bar, link bubble, tab switch, sidebar, page fullscreen, preset switch)
/// in both presets, measures each with a `FrameProbe` and checks that
/// nothing keeps animating once idle. Prints a table, then
/// "MOTION SELFTEST: n passed, m failed", and quits.
@MainActor
enum MotionSelfTest {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteMotionSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            let runner = Runner(controller)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("MOTION SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            try? await Task.sleep(nanoseconds: 200_000_000)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// `-KiteMotionDemo <scenario> [-KiteSlowAnimations 10]` (with `-KiteBackground YES`):
    /// prints "MOTION DEMO window <id>", then 3 s later "MOTION DEMO GO" and plays
    /// one transition, so a script can `screencapture -l <id>` it frame by frame.
    /// Scenarios: commandBar, commandBarClose, switcher, peek, peekClose, peekTab,
    /// split, splitClose, find, findClose, bubble, sidePanel, sidePanelClose, fullscreen,
    /// fullscreenExit, preset.
    static func runDemoIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, let demo = LaunchArguments.string("KiteMotionDemo"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(controller)
            let model = controller.model
            Preferences.shared.searchSuggestions = false
            try? await Task.sleep(nanoseconds: 300_000_000)
            let a = runner.page("Alpha", "#dde7ff", select: true)
            let b = runner.page("Beta", "#ffe9d6")
            let preview = Tab(url: nil)
            preview.owner = model
            preview.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://peek.example/")!),
                responseHTML: "<body style='background:#e6ffe6;font:32px -apple-system;margin:40px'><h1>Peek</h1></body>")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            switch demo {
            case "commandBarClose": controller.showCommandBar(.newTab)
            case "peekClose", "peekTab": controller.showPeek(preview, opener: a)
            case "splitClose": controller.splits.makeSplit(a, b, focus: a)
            case "findClose": controller.showFindBar(nil)
            case "sidePanelClose": BraveSidebar.show(.bookmarks, controller: controller)
            case "fullscreenExit": runJS(a.webView, "document.getElementById('v').requestFullscreen()")
            default: break
            }
            print("MOTION DEMO window \(controller.window?.windowNumber ?? 0)")
            fflush(stdout)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            print("MOTION DEMO GO")
            fflush(stdout)
            switch demo {
            case "commandBar": controller.showCommandBar(.newTab)
            case "commandBarClose": controller.dismissCommandBar()
            case "switcher": controller.handleSwitcherKey(backward: false)
            case "peek": controller.showPeek(preview, opener: a)
            case "peekClose": controller.closePeek()
            case "peekTab": controller.openPeekAsTab()
            case "split": controller.splits.makeSplit(a, b, focus: a)
            case "splitClose": if let group = controller.splitsIfLoaded?.visible { controller.splits.endSplit(group) }
            case "find": controller.showFindBar(nil)
            case "findClose": controller.webContainer.findBar.onClose?()
            case "bubble": controller.webContainer.setHoveredLink(URL(string: "https://example.com/some/link"))
            case "sidePanel": BraveSidebar.show(.bookmarks, controller: controller)
            case "sidePanelClose": BraveSidebar.hide(controller: controller)
            case "fullscreen": runJS(a.webView, "document.getElementById('v').requestFullscreen()")
            case "fullscreenExit": runJS(a.webView, "document.exitFullscreen()")
            case "preset":
                let all = Interface.allCases
                let next = all[((all.firstIndex(of: Preferences.shared.interface) ?? 0) + 1) % all.count]
                Preferences.shared.interface = next
            default: print("unknown demo")
            }
            _ = b
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            exit(0)
        }
    }

    /// Fire-and-forget script (synchronous context, like a click).
    private static func runJS(_ webView: WKWebView?, _ source: String) {
        webView?.evaluateJavaScript(source, completionHandler: nil)
    }

    @MainActor private final class Runner {
        let controller: BrowserWindowController
        var model: BrowserModel { controller.model }
        var log: [String] = []
        var rows: [String] = []
        var passed = 0, failed = 0
        var totals = FrameProbe.Result()
        private var preset: Interface = .brave
        private var savedDefaults: [String: Any?] = [:]
        private let keys = ["interface", "arcSidebarHidden", "searchSuggestions"]

        init(_ controller: BrowserWindowController) { self.controller = controller }

        func check(_ ok: Bool, _ name: String) {
            if ok { passed += 1; log.append("  ok   [\(preset.rawValue)] \(name)") }
            else { failed += 1; log.append("  FAIL [\(preset.rawValue)] \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        /// Runs `action`, then keeps the probe on for `settle` seconds (the animation).
        func measure(_ name: String, settle: Double = 0.4, _ action: () -> Void) async {
            guard let view = controller.window?.contentView else { return }
            let probe = FrameProbe()
            probe.start(on: view)
            await sleep(0.05)
            let start = CACurrentMediaTime()
            probe.mark()
            action()
            let sync = (CACurrentMediaTime() - start) * 1000
            await sleep(settle)
            let result = probe.stop()
            totals.frames += result.frames
            totals.dropped += result.dropped
            totals.stalls += result.stalls
            totals.worst = max(totals.worst, result.worst)
            totals.hz = max(totals.hz, result.hz)
            let label = "\(preset.rawValue) \(name)".padding(toLength: 34, withPad: " ", startingAt: 0)
            rows.append(String(format: "  %@ sync %6.1f ms  to screen %5.1f ms  frames %4d  dropped %3d  stalls %d  worst %5.1f ms",
                               label, sync, result.latency, result.frames, result.dropped, result.stalls, result.worst))
        }

        func page(_ title: String, _ color: String, select: Bool = false) -> Tab {
            let tab = model.newTab(url: nil, select: false)
            let html = "<html><head><title>\(title)</title></head><body style='font:32px -apple-system;margin:40px;"
                + "background:\(color)'><h1>\(title)</h1><p>Motion self-test.</p><video id=v width=320 height=180></video></body></html>"
            tab.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://\(title.lowercased()).example/")!),
                                                   responseHTML: html)
            if select { model.select(tab) }
            return tab
        }

        func run() async {
            log.append("Motion self-test")
            let defaults = UserDefaults.standard.persistentDomain(forName: IsolatedDefaults.domainName) ?? [:]
            for key in keys { savedDefaults[key] = defaults[key] }
            Preferences.shared.searchSuggestions = false
            unitChecks()
            for preset in Interface.allCases {
                await runPreset(preset)
            }
            await idleChecks()
            for (key, value) in savedDefaults {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            log.append("Frame probe (\(Int(totals.hz)) Hz display link, main thread):")
            log.append(contentsOf: rows)
            log.append(String(format: "  F key → page full screen (key event to native overlay): %@ ms",
                              fKeyLatencies.map { String(format: "%.1f", $0) }.joined(separator: ", ")))
            log.append("  TOTAL frames \(totals.frames)  dropped \(totals.dropped)  stalls \(totals.stalls)  worst \(String(format: "%.1f", totals.worst)) ms")
        }

        func runPreset(_ preset: Interface) async {
            await measure("preset switch", settle: 0.5) {
                self.preset = preset
                Preferences.shared.interface = preset
            }
            if preset.isSidebarStyle, model.allTabs.isEmpty { _ = page("Start", "#fff") }
            let a = page("Alpha", "#f4f7ff", select: true)
            let b = page("Beta", "#fff7f0")
            await sleep(1.0)
            model.select(b)
            await sleep(0.3)
            model.select(a)
            await sleep(0.3)

            // Tab switch (content swap).
            await measure("tab switch") { self.model.select(b) }
            await measure("tab switch back") { self.model.select(a) }

            // Command bar.
            await measure("command bar open") { self.controller.showCommandBar(.newTab) }
            check(controller.commandBarView != nil, "command bar opens")
            await measure("command bar close") { self.controller.dismissCommandBar() }
            check(controller.commandBarView == nil && !hasSubview(CommandBar.self), "command bar closes and leaves the window after its fade")

            // ⌃Tab switcher.
            await measure("switcher open") { self.controller.handleSwitcherKey(backward: false) }
            check(controller.tabSwitcherView != nil, "switcher opens")
            await measure("switcher close") { self.controller.finishSwitcher(commit: false) }
            check(controller.tabSwitcherView == nil && !hasSubview(TabSwitcher.self), "switcher closes and leaves the window")

            // Peek.
            let preview = Tab(url: nil)
            preview.owner = model
            preview.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://peek.example/")!),
                                                       responseHTML: "<h1 style='font:32px -apple-system;margin:40px'>Peek</h1>")
            await sleep(0.3)
            await measure("peek open", settle: 0.45) { self.controller.showPeek(preview, opener: a) }
            check(controller.peek != nil, "Peek opens")
            await measure("peek close") { self.controller.closePeek() }
            check(controller.peek == nil && !controller.webContainer.subviews.contains { $0 is PeekView }, "Peek closes and leaves the page area")

            // Peek → tab: the card zooms into the page over the dimmed opener.
            let kept = Tab(url: nil)
            kept.owner = model
            kept.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://kept.example/")!),
                                                    responseHTML: "<h1 style='font:32px -apple-system;margin:40px'>Kept</h1>")
            await sleep(0.3)
            controller.showPeek(kept, opener: a)
            await sleep(0.3)
            await measure("peek → tab", settle: 0.45) { self.controller.openPeekAsTab() }
            let leftovers = controller.webContainer.subviews.filter { $0 is PeekScrim || $0 is PeekView || ($0 === a.webView) }
            check(model.selectedTab === kept && kept.webView?.superview === controller.webContainer && leftovers.isEmpty
                  && kept.webView?.layer?.animationKeys()?.isEmpty != false,
                  "Peek → tab: the page takes the page area, the opener and scrim leave after the zoom")
            model.close(kept)
            model.select(a)
            await sleep(0.2)

            // Split view.
            await measure("split open") { self.controller.splits.makeSplit(a, b, focus: a) }
            check(controller.splitsIfLoaded?.visible != nil, "split opens")
            await measure("split close") {
                if let group = self.controller.splitsIfLoaded?.visible { self.controller.splits.endSplit(group) }
            }
            if model.selectedTab !== a { model.select(a) }
            await sleep(0.2)

            // Find bar.
            await measure("find bar show") { self.controller.showFindBar(nil) }
            check(controller.webContainer.isFindBarVisible, "find bar shows")
            await measure("find bar hide") { self.controller.webContainer.findBar.onClose?() }
            check(!controller.webContainer.isFindBarVisible && controller.webContainer.findBar.isHidden, "find bar hides after its fade")
            controller.showFindBar(nil)
            controller.webContainer.findBar.onClose?()
            controller.showFindBar(nil)   // reopened during the fade
            await sleep(0.3)
            check(controller.webContainer.isFindBarVisible && controller.webContainer.findBar.alphaValue == 1,
                  "find bar reopened mid-fade stays")
            controller.webContainer.findBar.onClose?()
            await sleep(0.3)

            // Link status bubble.
            await measure("link bubble show", settle: 0.25) {
                self.controller.webContainer.setHoveredLink(URL(string: "https://example.com/a/long/link")!)
            }
            await measure("link bubble hide", settle: 0.3) { self.controller.webContainer.setHoveredLink(nil) }
            check(controller.webContainer.subviews.first { $0 is StatusBubble }?.isHidden == true, "link bubble hides after its fade")

            // Sidebar (Arc: hide sidebar; Brave has none).
            if controller.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserWindowController.toggleSidebar(_:)), keyEquivalent: "")) {
                await measure("sidebar toggle", settle: 0.5) { self.controller.toggleSidebar(nil) }
                await measure("sidebar toggle back", settle: 0.5) { self.controller.toggleSidebar(nil) }
            }

            // Side panel (bookmarks / reading list / history): Arc only.
            if BraveSidebar.isAvailable {
                await measure("side panel open", settle: 0.4) { BraveSidebar.show(.bookmarks, controller: self.controller) }
                check(BraveSidebar.isVisible(controller: controller), "side panel opens")
                await measure("side panel close", settle: 0.4) { BraveSidebar.hide(controller: self.controller) }
                check(!BraveSidebar.isVisible(controller: controller)
                      && !controller.webContainer.subviews.contains { $0 is SidebarView }, "side panel closes and leaves after its slide")
            }

            // Page fullscreen (background mode: the window stays, the page fills it).
            if let webView = a.webView {
                await measure("page fullscreen enter", settle: 0.5) {
                    webView.evaluateJavaScript("document.getElementById('v').requestFullscreen()", completionHandler: nil)
                }
                check(PageFullscreen.shared.isFullscreen(webView), "page fullscreen entered")
                await measure("page fullscreen exit", settle: 0.5) {
                    webView.evaluateJavaScript("document.exitFullscreen()", completionHandler: nil)
                }
                check(!PageFullscreen.shared.isFullscreen(webView) && !hasSubview(FullscreenOverlay.self)
                      && webView.superview === controller.webContainer, "page fullscreen left, backdrop gone")
                // F: a real key event through WebKit (the video on the page).
                var start = CACurrentMediaTime()
                await measure("F key fullscreen", settle: 0.5) {
                    start = CACurrentMediaTime()
                    self.press("f", code: 3, webView)
                }
                let latency = PageFullscreen.shared.lastEnterTime > start ? (PageFullscreen.shared.lastEnterTime - start) * 1000 : -1
                fKeyLatencies.append(latency)
                check(PageFullscreen.shared.isFullscreen(webView), "F enters page full screen")
                await measure("F key exit", settle: 0.5) { self.press("f", code: 3, webView) }
                check(!PageFullscreen.shared.isFullscreen(webView), "F again leaves")
            }

            // New tab, closed again.
            var opened: Tab?
            await measure("new tab") { opened = self.model.newTab(url: nil) }
            await measure("close tab") { if let opened { self.model.close(opened) } }
            if controller.commandBarView != nil { controller.dismissCommandBar() }
            model.select(a)
            await sleep(0.2)
            for tab in [a, b] { model.close(tab) }
            await sleep(0.2)
        }

        var fKeyLatencies: [Double] = []

        func hasSubview<T: NSView>(_ type: T.Type) -> Bool {
            controller.window?.contentView?.subviews.contains { $0 is T && !$0.isHidden } ?? false
        }

        func press(_ key: String, code: UInt16, _ webView: WKWebView) {
            controller.window?.makeFirstResponder(webView)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: controller.window?.windowNumber ?? 0, context: nil, characters: key,
                                                   charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { continue }
                type == .keyDown ? webView.keyDown(with: event) : webView.keyUp(with: event)
            }
        }

        /// Motion's math and Reduce Motion, without a window.
        func unitChecks() {
            preset = Preferences.shared.interface
            let frame = CGRect(x: 10, y: 20, width: 100, height: 50), target = CGRect(x: 0, y: 0, width: 200, height: 100)
            var ok = true
            for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5)] {
                let t = CATransform3DGetAffineTransform(Motion.transform(from: frame, onto: target, anchor: anchor))
                let position = CGPoint(x: frame.minX + anchor.x * frame.width, y: frame.minY + anchor.y * frame.height)
                for (corner, expected) in [(CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)), (CGPoint(x: 100, y: 50), CGPoint(x: 200, y: 100))] {
                    let local = CGPoint(x: corner.x - anchor.x * frame.width, y: corner.y - anchor.y * frame.height)
                    let mapped = local.applying(t)
                    let screen = CGPoint(x: position.x + mapped.x, y: position.y + mapped.y)
                    if abs(screen.x - expected.x) > 0.01 || abs(screen.y - expected.y) > 0.01 { ok = false }
                }
            }
            let delay = BraveTabStrip.hoverDelay
            check(delay(38, 38, 248) == 0.3 && delay(150, 38, 248) > 0.3 && delay(247, 38, 248) < 0.8 &&
                  delay(248, 38, 248) == 1.3, "Brave hover delay follows tab width and the full-width reading delay")
            check(ok, "Motion.transform maps a frame onto a rectangle (any anchor point)")
            let layer = CALayer()
            layer.bounds = CGRect(x: 0, y: 0, width: 100, height: 40)
            let center = CATransform3DGetAffineTransform(Motion.scale(0.5, of: layer))
            let mid = CGPoint(x: 50 - layer.anchorPoint.x * 100, y: 20 - layer.anchorPoint.y * 40).applying(center)
            check(abs(mid.x - (50 - layer.anchorPoint.x * 100)) < 0.01, "Motion.scale keeps the center in place")
            Motion.reduceMotionOverride = true
            Motion.appear(layer, from: Motion.scale(0.9, of: layer))
            let keys = ((layer.animation(forKey: "kite.appear") as? CAAnimationGroup)?.animations ?? []).compactMap { ($0 as? CAPropertyAnimation)?.keyPath }
            check(keys == ["opacity"], "Reduce Motion: appear only fades (\(keys))")
            Motion.reduceMotionOverride = false
            layer.removeAllAnimations()
            Motion.appear(layer, from: Motion.scale(0.9, of: layer))
            let moving = ((layer.animation(forKey: "kite.appear") as? CAAnimationGroup)?.animations ?? []).compactMap { ($0 as? CAPropertyAnimation)?.keyPath }
            check(moving == ["opacity", "transform"], "appear fades and moves (\(moving))")
            Motion.reduceMotionOverride = nil
            check(Motion.Duration.long <= 0.2 && Motion.Duration.medium <= 0.2, "transitions stay snappy (≤ 0.2 s)")
        }

        /// Once everything settled, no layer of the window may still animate
        /// (except a loading spinner while a page loads): idle costs nothing.
        func idleChecks() async {
            await sleep(1.0)
            var running: [String] = []
            func walk(_ layer: CALayer, _ path: String) {
                for key in layer.animationKeys() ?? [] { running.append("\(path)/\(type(of: layer)):\(key)") }
                for sub in layer.sublayers ?? [] { walk(sub, path + "/" + String(describing: type(of: sub))) }
            }
            if let root = controller.window?.contentView?.superview?.layer { walk(root, "") }
            check(running.isEmpty, "no animations left running when idle" + (running.isEmpty ? "" : ": \(running.prefix(6))"))
            check(controller.commandBarView == nil && controller.tabSwitcherView == nil && controller.peek == nil,
                  "no overlays left behind")
            // CPU while idle (2 s).
            func cpu() -> Double {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
                    + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
            }
            let before = cpu()
            await sleep(2.0)
            let idle = cpu() - before
            log.append(String(format: "  idle CPU over 2 s: %.1f ms", idle))
            check(idle < 200, "idle CPU stays low")
        }
    }
}
#endif
