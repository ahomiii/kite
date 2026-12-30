#if DEBUG
import AppKit
import WebKit

/// Debug-only: the window server's drag region of a window, as AppKit computes
/// it (the titlebar's draggable frame minus the views that block moves there).
/// A mouse-down inside it starts a window move in the window server, before
/// (and regardless of) what the view under the mouse does.
@MainActor
enum WindowDragRegion {
    private typealias RectGetter = @convention(c) (AnyObject, Selector) -> NSRect
    private typealias RegionGetter = @convention(c) (AnyObject, Selector, NSRect) -> OpaquePointer?
    private typealias PointInRegion = @convention(c) (OpaquePointer, UnsafePointer<CGPoint>) -> Bool
    private typealias Release = @convention(c) (OpaquePointer) -> Int32

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let pointInRegion: PointInRegion? = dlsym(skyLight, "CGSPointInRegion").map { unsafeBitCast($0, to: PointInRegion.self) }
    private static let release: Release? = dlsym(skyLight, "CGSReleaseRegion").map { unsafeBitCast($0, to: Release.self) }

    /// The titlebar band the window server may drag the window by (window coordinates).
    static func draggableFrame(_ window: NSWindow) -> NSRect? {
        let selector = NSSelectorFromString("_draggableFrame")
        guard window.responds(to: selector), let imp = window.method(for: selector) else { return nil }
        return unsafeBitCast(imp, to: RectGetter.self)(window, selector)
    }

    /// Whether a mouse-down at `point` (window coordinates) would move the
    /// window in the window server. nil: AppKit's private API is missing.
    static func movesWindow(_ window: NSWindow, at point: NSPoint) -> Bool? {
        let selector = NSSelectorFromString("_regionForOpaqueViewsBlockingDraggableFrame:")
        guard let frame = draggableFrame(window), let pointInRegion, window.responds(to: selector),
              let imp = window.method(for: selector) else { return nil }
        guard frame.contains(point) else { return false }
        guard let region = unsafeBitCast(imp, to: RegionGetter.self)(window, selector, frame) else { return true }
        var p = CGPoint(x: point.x, y: point.y)
        let blocked = pointInRegion(region, &p)
        _ = release?(region)
        return !blocked
    }
}

/// Debug-only checks of tab dragging in every preset, driven by real mouse
/// events synthesized in-process and posted to Kite's own event queue (never
/// to the system): the window server's drag region leaves tabs to the app,
/// reordering keeps the window still, tabs tear off into windows, attach to
/// other windows' strips mid-drag, a lone tab drags its window, and empty
/// strip space still drags (and double-click zooms) the window.
///
/// Run invisibly (windows stay off every screen; preferences it changes are put back):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteTabDragSelfTest YES
/// Prints "TABDRAG SELFTEST: n passed, m failed" and quits.
/// `-KiteTabDragDiag YES` instead prints, per preset, which views of the
/// window's top band the window server would drag the window by.
@MainActor
enum TabDragSelfTest {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, !started else { return }
        if LaunchArguments.bool("KiteTabDragDiag") {
            started = true
            SessionStore.shared.windowsProvider = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { diagnose(controller, presets: Interface.allCases) }
            return
        }
        if let demo = LaunchArguments.string("KiteTabDragDemo") {
            started = true
            SessionStore.shared.windowsProvider = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let runner = Runner(controller)
                runner.demo(demo) { exit(0) }
            }
            return
        }
        guard LaunchArguments.bool("KiteTabDragSelfTest") else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let runner = Runner(controller)
            runner.run {
                print(runner.log.joined(separator: "\n"))
                print("TABDRAG SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(runner.failed == 0 ? 0 : 1) }
            }
        }
    }

    // MARK: Diagnostics

    private static func diagnose(_ controller: BrowserWindowController, presets: [Interface]) {
        guard let preset = presets.first else { exit(0) }
        Preferences.shared.interface = preset
        let model = controller.model
        while model.stripTabs.count < 4 { model.newTab(url: nil, select: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let window = controller.window, let theme = window.contentView?.superview else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            print("== \(preset.rawValue) window \(window.frame.size) draggable \(WindowDragRegion.draggableFrame(window) ?? .zero)")
            var stats: [String: (moves: Int, total: Int)] = [:]
            let h = window.frame.height
            for y in stride(from: h - 2, to: h - 130, by: -4) {
                for x in stride(from: CGFloat(2), to: window.frame.width, by: 8) {
                    let p = NSPoint(x: x, y: y)
                    let hit = theme.hitTest(theme.convert(p, from: nil))
                    let name = hit.map { String(describing: type(of: $0)) } ?? "nil"
                    let moves = WindowDragRegion.movesWindow(window, at: p) ?? false
                    var s = stats[name] ?? (0, 0)
                    s.total += 1
                    if moves { s.moves += 1 }
                    stats[name] = s
                }
            }
            for (name, s) in stats.sorted(by: { $0.key < $1.key }) {
                print(String(format: "  %-36@ moves window at %4d of %4d sampled points", name as NSString, s.moves, s.total))
            }
            fflush(stdout)
            diagnose(controller, presets: Array(presets.dropFirst()))
        }
    }

    // MARK: Runner

    @MainActor private final class Runner {
        let main: BrowserWindowController
        let app = NSApp.delegate as! AppDelegate
        var log: [String] = []
        var passed = 0
        var failed = 0
        private var label = ""
        private var saved: [String: Any?] = [:]
        private let keys = ["interface", "showBookmarksBar", "arcSidebarHidden"]
        /// Far right of every screen: windows placed past it never show.
        private let offscreenX = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }.maxX + 1200
        private let offscreenY = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }.minY + 50

        init(_ main: BrowserWindowController) { self.main = main }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL [\(label)] \(name)") }
        }

        /// (label, wait after, step): one step per main-queue turn; posted events run in between.
        private var steps: [(String, TimeInterval, () -> Void)] = []

        func run(_ done: @escaping () -> Void) {
            log.append("Tab drag self-test")
            let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
            for key in keys { saved[key] = domain[key] }
            for setup in [Setup(interface: .brave), Setup(interface: .arc)] {
                addSteps(for: setup)
            }
            steps.append(("restore", 0.1, restore))
            next(0, done)
        }

        private func next(_ index: Int, _ done: @escaping () -> Void) {
            guard index < steps.count else { done(); return }
            let (name, wait, step) = steps[index]
            label = name
            step()
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.next(index + 1, done) }
        }

        private func restore() {
            closeExtraWindows()
            for key in keys {
                if let value = saved[key] ?? nil { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            check(TabDragSession.current == nil, "no drag left running")
            check(!NSApp.isActive, "the tests never activated Kite")
        }

        struct Setup {
            var interface: Interface
            var name: String { interface.rawValue }
        }

        /// Screenshot demo: holds a drag at each stage (printing the window
        /// numbers for `screencapture -l`): lifted in the strip, torn off,
        /// attached to the other window. `name`: brave (names the screenshots).
        func demo(_ name: String, _ done: @escaping () -> Void) {
            Preferences.shared.interface = .brave
            let model = main.model
            for tab in model.allTabs { model.close(tab) }
            let titles = ["Kite", "Docs", "News", "Mail", "Maps"]
            let tabs = titles.enumerated().map { i, title -> Tab in
                let tab = model.newTab(url: nil, select: false)
                let html = "<html><head><title>\(title)</title></head><body style='font:40px -apple-system;margin:60px;"
                    + "background:hsl(\(i * 60),60%,92%)'><h1>\(title)</h1></body></html>"
                tab.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://\(title.lowercased()).example/")!), responseHTML: html)
                return tab
            }
            model.select(tabs[1])
            place(main, row: 0)
            let other = openWindow(tabs: 3, row: 1)
            second = other
            func report(_ phase: String) {
                let windows = app.windows.compactMap { $0.window }.filter(\.isVisible)
                print("DEMO \(phase) windows: \(windows.map { "\($0.windowNumber)" }.joined(separator: ","))")
                for controller in app.windows {
                    let web = controller.model.selectedTab?.webView
                    print("  window \(controller.window?.windowNumber ?? 0): selected \(controller.model.selectedTab?.displayTitle ?? "-"), "
                          + "web view in window \(web?.window === controller.window), frame \(web?.frame ?? .zero), hidden \(web?.isHiddenOrHasHiddenAncestor ?? true)")
                }
                fflush(stdout)
                // In-process render of each window's views and layers (web content is drawn out of process: blank).
                guard let dir = LaunchArguments.string("KiteTabDragShots") else { return }
                for (n, window) in windows.enumerated() {
                    guard let view = window.contentView, let layer = view.layer else { continue }
                    let scale = window.backingScaleFactor
                    let size = view.bounds.size
                    guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                    context.scaleBy(x: scale, y: scale)
                    if view.isFlipped { context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1) }
                    layer.presentation()?.render(in: context) ?? layer.render(in: context)
                    guard let image = context.makeImage() else { continue }
                    let rep = NSBitmapImageRep(cgImage: image)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name)-\(phase)-\(n + 1).png"))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                guard let window = main.window, let from = center(of: tabs[0], in: main), let to = gap(before: tabs[3], in: main) else { return }
                // 1. Lifted and moving along the strip (no release yet).
                NSApp.postEvent(event(.leftMouseDown, window, from), atStart: false)
                for k in 1...10 {
                    let t = CGFloat(k) / 10
                    NSApp.postEvent(event(.leftMouseDragged, window, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)), atStart: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { report("lifted") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [self] in
                    // 2. Out of the strip: torn off (the session holds the drag while no events come).
                    let out = to + outward(main)
                    for k in 1...8 {
                        let t = CGFloat(k) / 8
                        NSApp.postEvent(event(.leftMouseDragged, window, NSPoint(x: to.x + (out.x - to.x) * t, y: to.y + (out.y - to.y) * t)), atStart: false)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { report("torn-off") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {}
                }
                // 3. Over the other window's strip: attached there, still dragging.
                DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [self] in
                    guard let target = gap(before: other.model.stripTabs[1], in: other), let otherWindow = other.window else { return }
                    let p = otherWindow.convertPoint(toScreen: target)
                    for k in 0...6 { NSApp.postEvent(event(.leftMouseDragged, nil, NSPoint(x: p.x - CGFloat(6 - k) * 4, y: p.y)), atStart: false) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { report("attached") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        NSApp.postEvent(self.event(.leftMouseUp, nil, p), atStart: false)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            report("dropped")
                            // Baseline: the menu's Move Tab to Another Window (no drag at all).
                            if let news = tabs.first(where: { $0.displayTitle == "News" }) {
                                self.main.model.select(news)
                                TabGroupActions.moveTab(news, from: self.main, to: other)
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { report("menu-moved"); done() }
                        }
                    }
                }
            }
        }

        // MARK: Windows and events

        var second: BrowserWindowController?
        var lone: BrowserWindowController?

        private func closeExtraWindows() {
            for controller in app.windows where controller !== main { controller.window?.close() }
            second = nil
            lone = nil
        }

        private func place(_ controller: BrowserWindowController, row: Int, column: Int = 0) {
            controller.window?.setFrame(NSRect(x: offscreenX + CGFloat(column) * 1500, y: offscreenY + CGFloat(row) * 1000,
                                               width: 1280, height: 820), display: false)
            controller.window?.contentView?.layoutSubtreeIfNeeded()
        }

        private func openWindow(tabs: Int, row: Int, column: Int = 0) -> BrowserWindowController {
            let model = BrowserModel(isPrivate: false)
            for i in 0..<tabs { model.newTab(url: URL(string: "about:blank#w\(row)\(column)-\(i)"), select: i == 0) }
            let controller = app.openWindow(model: model)
            place(controller, row: row, column: column)
            return controller
        }

        private func event(_ type: NSEvent.EventType, _ window: NSWindow?, _ point: NSPoint, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks,
                               pressure: type == .leftMouseUp ? 0 : 1)!
        }

        /// Posts a drag to Kite's own queue: mouse-down and the first moves in
        /// `window` (window coordinates; they reach the view under the mouse),
        /// later moves and the release in screen coordinates (the drag session
        /// reads them whatever window they belong to). Moves are split into steps.
        private func postDrag(in window: NSWindow, from start: NSPoint, inWindow: [NSPoint], screen: [NSPoint] = []) {
            var events = [event(.leftMouseDown, window, start)]
            var last = start
            for point in inWindow {
                for k in 1...4 {
                    let t = CGFloat(k) / 4
                    events.append(event(.leftMouseDragged, window, NSPoint(x: last.x + (point.x - last.x) * t, y: last.y + (point.y - last.y) * t)))
                }
                last = point
            }
            var lastScreen = window.convertPoint(toScreen: last)
            for point in screen {
                for k in 1...6 {
                    let t = CGFloat(k) / 6
                    events.append(event(.leftMouseDragged, nil, NSPoint(x: lastScreen.x + (point.x - lastScreen.x) * t,
                                                                         y: lastScreen.y + (point.y - lastScreen.y) * t)))
                }
                lastScreen = point
            }
            events.append(screen.isEmpty ? event(.leftMouseUp, window, last) : event(.leftMouseUp, nil, lastScreen))
            for e in events { NSApp.postEvent(e, atStart: false) }
        }

        // MARK: Per-preset geometry

        /// The tab list views of a window, and a tab's center in window coordinates.
        private func center(of tab: Tab, in controller: BrowserWindowController) -> NSPoint? {
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            if let brave = controller.chrome as? BraveChrome {
                guard let f = brave.strip.frame(of: tab), f.width > 0 else { return nil }
                return brave.strip.convert(NSPoint(x: f.midX - 20, y: f.midY), to: nil)
            }
            if let arc = controller.chrome as? ArcChrome, let row = arc.sidebar.currentSpace?.row(for: tab), let superview = row.superview {
                return superview.convert(NSPoint(x: row.frame.midX, y: row.frame.midY), to: nil)
            }
            return nil
        }

        /// The order the tab list shows.
        private func shown(_ controller: BrowserWindowController) -> [Tab] {
            controller.model.stripTabs
        }

        /// A point of the list in window coordinates where `index` would be inserted (between tabs).
        private func gap(before tab: Tab, in controller: BrowserWindowController) -> NSPoint? {
            guard let c = center(of: tab, in: controller) else { return nil }
            if let brave = controller.chrome as? BraveChrome, let f = brave.strip.frame(of: tab) {
                return brave.strip.convert(NSPoint(x: f.minX + 12, y: f.midY), to: nil)
            }
            return c
        }

        /// How a tab leaves the list: down (Brave's strip).
        private func outward(_ controller: BrowserWindowController) -> NSPoint {
            NSPoint(x: 30, y: -220)
        }

        // MARK: Steps

        private func addSteps(for setup: Setup) {
            let name = setup.name
            var tabs: [Tab] = []
            var before: [Tab] = []
            var frame = NSRect.zero
            var windowCount = 0
            var torn: Tab?
            var moved: Tab?
            var loneOrigin = NSPoint.zero
            var loneDelta = NSPoint.zero

            steps.append(("\(name): setup", 0.5, { [self] in
                closeExtraWindows()
                log.append("\(name)")
                Preferences.shared.interface = setup.interface
                if let arc = main.chrome as? ArcChrome {
                    arc.setSidebarHidden(false, animated: false)
                    arc.dismissCommandBar(restoreFocus: false)
                }
                let model = main.model
                for tab in model.allTabs { model.close(tab) }
                tabs = (0..<5).map { model.newTab(url: URL(string: "about:blank#t\($0)"), select: false) }
                model.select(tabs[4])
                place(main, row: 0)
                second = openWindow(tabs: 3, row: 1)
                lone = openWindow(tabs: 1, row: 0, column: 1)
            }))

            // 1. The window server leaves tabs to the app; the window still drags from empty space.
            steps.append(("\(name): drag region", 0.2, { [self] in
                guard let window = main.window else { check(false, "window"); return }
                window.displayIfNeeded()
                var blocked = 0, inBand = 0
                for tab in shown(main) {
                    guard let c = center(of: tab, in: main) else { continue }
                    if WindowDragRegion.draggableFrame(window)?.contains(c) == true { inBand += 1 }
                    if WindowDragRegion.movesWindow(window, at: c) == false { blocked += 1 }
                }
                check(blocked == shown(main).count, "no tab moves the window (\(blocked)/\(shown(main).count), \(inBand) in the titlebar band)")
                guard let theme = window.contentView?.superview, let band = WindowDragRegion.draggableFrame(window) else { return }
                // Buttons and fields in the band never move the window either.
                var leaks: Set<String> = []
                for y in stride(from: band.minY + 2.5, to: band.maxY - 1, by: 6) {
                    for x in stride(from: CGFloat(100.5), to: window.frame.width - 4, by: 12) {
                        let p = NSPoint(x: x, y: y)
                        guard let hit = theme.hitTest(theme.convert(p, from: nil)), TitlebarDragRegion.blocksWindowMoves(hit) || hit is NSControl
                        else { continue }
                        if WindowDragRegion.movesWindow(window, at: p) == true {
                            leaks.insert("\(type(of: hit)) at \(Int(p.x)),\(Int(p.y)) in \(hit.convert(hit.bounds, to: nil).integral)")
                        }
                    }
                }
                check(leaks.isEmpty, "controls in the titlebar band take their own drags (leaks: \(leaks.sorted()))")
                // Empty strip / sidebar space drags the window (app-side) and double-click zooms.
                var empty: NSPoint?
                for y in stride(from: band.maxY - 6, to: band.minY, by: -6) where empty == nil {
                    for x in stride(from: window.frame.width - 50, to: 120, by: -6) {
                        let p = NSPoint(x: x, y: y)
                        guard WindowDragRegion.movesWindow(window, at: p) == false, let hit = theme.hitTest(theme.convert(p, from: nil)),
                              hit is BraveTabStrip || hit is ArcSidebarView else { continue }
                        if let strip = hit as? BraveTabStrip, strip.tabLayer(at: strip.convert(p, from: nil)) != nil { continue }
                        empty = p
                        break
                    }
                }
                if let empty {
                    TitlebarDragRegion.testLog.removeAll()
                    let start = window.frame
                    window.sendEvent(event(.leftMouseDown, window, empty))
                    window.sendEvent(event(.leftMouseUp, window, empty))
                    window.sendEvent(event(.leftMouseDown, window, empty, clicks: 2))
                    window.sendEvent(event(.leftMouseUp, window, empty, clicks: 2))
                    check(TitlebarDragRegion.testLog == ["drag", "double-click"],
                          "empty space drags the window, double-click zooms (\(TitlebarDragRegion.testLog))")
                    check(window.frame == start && shown(main) == main.model.stripTabs || setup.interface != .brave, "nothing else happened")
                } else {
                    check(false, "found empty strip / sidebar space in the titlebar band")
                }
            }))

            if setup.interface == .arc {
                addArcSteps(name: name, tabs: { tabs })
                return
            }

            // 2. Reorder within the list: the window stays put, the order changes.
            steps.append(("\(name): reorder", 0.6, { [self] in
                guard let window = main.window, let from = center(of: tabs[0], in: main), let to = gap(before: tabs[3], in: main) else {
                    check(false, "tab geometry"); return
                }
                before = shown(main)
                frame = window.frame
                windowCount = app.windows.count
                let mid = NSPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
                postDrag(in: window, from: from, inWindow: [mid, to])
            }))
            steps.append(("\(name): reorder result", 0.05, { [self] in
                let after = shown(main)
                check(main.window?.frame == frame, "dragging a tab sideways leaves the window where it is")
                check(app.windows.count == windowCount, "no window opened")
                check(after.firstIndex(of: tabs[0]) ?? 0 > before.firstIndex(of: tabs[0]) ?? 0 && Set(after) == Set(before),
                      "the tab moved along the list (\(before.compactMap { before.firstIndex(of: $0) }) → \(after.compactMap { before.firstIndex(of: $0) }))")
            }))

            // 2b. Let go over the middle of another tab: both open side by side.
            steps.append(("\(name): onto a tab", 0.8, { [self] in
                guard let window = main.window, let from = center(of: tabs[1], in: main), let to = center(of: tabs[2], in: main) else {
                    check(false, "tab geometry"); return
                }
                postDrag(in: window, from: from, inWindow: [NSPoint(x: (from.x + to.x) / 2, y: from.y), to])
            }))
            steps.append(("\(name): onto a tab result", 0.05, { [self] in
                let pair = main.splitsIfLoaded?.group(for: tabs[1])?.tabs
                check(pair == [tabs[2], tabs[1]], "dropped onto a tab: both open in a split (\(pair?.count ?? 0) panes)")
                main.splitsIfLoaded?.endAll()
            }))

            // 3. Drag out of the list and release: a new window with the tab.
            steps.append(("\(name): tear off", 0.8, { [self] in
                guard let window = main.window, let from = center(of: tabs[1], in: main) else { check(false, "tab geometry"); return }
                windowCount = app.windows.count
                torn = tabs[1]
                let out = outward(main)
                let screenStart = window.convertPoint(toScreen: from)
                postDrag(in: window, from: from, inWindow: [NSPoint(x: from.x + 6, y: from.y), from + out],
                         screen: [NSPoint(x: screenStart.x + out.x + 40, y: screenStart.y + out.y - 30)])
            }))
            steps.append(("\(name): tear off result", 0.05, { [self] in
                guard let torn else { return }
                let holder = app.windows.first { $0.model.contains(torn) }
                check(app.windows.count == windowCount + 1, "released outside a strip: a new window (\(windowCount) → \(app.windows.count))")
                check(holder != nil && holder !== main && holder?.model.allTabs.count == 1, "the tab is alone in the new window")
                check(!main.model.contains(torn) && main.window?.frame == frame, "it left the source window, which stayed put")
                check(holder?.window?.frame.intersects(NSScreen.screens.map(\.frame).reduce(.zero) { $0.union($1) }) == false,
                      "test windows stay off screen")
                if let holder, holder !== main { holder.window?.close() }
            }))

            // 4. Drag into another window's list mid-drag (Chrome attaches live), release there.
            steps.append(("\(name): attach to another window", 0.8, { [self] in
                guard let window = main.window, let second, let from = center(of: tabs[2], in: main),
                      let target = gap(before: second.model.stripTabs[1], in: second), let secondWindow = second.window
                else {
                    check(false, "geometry (\(center(of: tabs[2], in: main) != nil), \(main.model.contains(tabs[2])), \(second.map { gap(before: $0.model.stripTabs[1], in: $0) != nil } ?? false))")
                    return
                }
                moved = tabs[2]
                windowCount = app.windows.count
                let out = outward(main)
                let targetScreen = secondWindow.convertPoint(toScreen: target)
                postDrag(in: window, from: from, inWindow: [NSPoint(x: from.x + 6, y: from.y), from + out],
                         screen: [NSPoint(x: targetScreen.x, y: targetScreen.y - 150),
                                  targetScreen, NSPoint(x: targetScreen.x + 4, y: targetScreen.y)])
            }))
            steps.append(("\(name): attach result", 0.05, { [self] in
                guard let moved, let second else { return }
                check(second.model.contains(moved) && !main.model.contains(moved), "the tab moved into the other window")
                check(app.windows.count == windowCount, "the torn-off window closed once the tab attached (\(windowCount) → \(app.windows.count))")
                let index = second.model.currentSpace.tabs.firstIndex(of: moved)
                check(index == 1 || index == 2, "it landed where it was dropped (index \(index ?? -1))")
                check(second.model.selectedTab === moved, "the attached tab is selected")
            }))

            // 5. Attach, then drag out again before releasing: a new window after all.
            steps.append(("\(name): attach and leave again", 0.8, { [self] in
                guard let window = main.window, let second, let from = center(of: tabs[3], in: main), let secondWindow = second.window,
                      let target = gap(before: second.model.stripTabs[1], in: second) else { check(false, "geometry"); return }
                windowCount = app.windows.count
                TabDragSession.trace.removeAll()
                torn = tabs[3]
                let out = outward(main)
                let targetScreen = secondWindow.convertPoint(toScreen: target)
                let back = outward(second)
                postDrag(in: window, from: from, inWindow: [NSPoint(x: from.x + 6, y: from.y), from + out],
                         screen: [targetScreen,
                                  NSPoint(x: targetScreen.x + back.x, y: targetScreen.y + back.y)])
            }))
            steps.append(("\(name): leave again result", 0.05, { [self] in
                guard let torn, let second else { return }
                let holder = app.windows.first { $0.model.contains(torn) }
                check(holder != nil && holder !== main && holder !== second && holder?.model.allTabs.count == 1,
                      "dragged back out of the other window: a window of its own (\(TabDragSession.trace))")
                check(app.windows.count == windowCount + 1, "exactly one new window (\(windowCount) → \(app.windows.count))")
                if let holder, holder !== main, holder !== second { holder.window?.close() }
            }))

            // 6. A window's only tab drags the window itself (and merges into another strip).
            steps.append(("\(name): lone tab moves its window", 0.8, { [self] in
                guard let lone, let window = lone.window, let tab = lone.model.stripTabs.first, let from = center(of: tab, in: lone)
                else { check(false, "lone window"); return }
                loneOrigin = window.frame.origin
                windowCount = app.windows.count
                let s = window.convertPoint(toScreen: from)
                let start = NSPoint(x: from.x + 8, y: from.y)
                loneDelta = NSPoint(x: 70, y: -45)
                let startScreen = window.convertPoint(toScreen: start)
                postDrag(in: window, from: from, inWindow: [start],
                         screen: [NSPoint(x: s.x + 30, y: s.y - 20), NSPoint(x: startScreen.x + loneDelta.x, y: startScreen.y + loneDelta.y)])
            }))
            steps.append(("\(name): lone tab result", 0.05, { [self] in
                guard let lone, let window = lone.window else { return }
                let o = window.frame.origin
                // (The window starts following once the drag passes its 4 pt threshold.)
                check(abs(o.x - loneOrigin.x - loneDelta.x) <= 4 && abs(o.y - loneOrigin.y - loneDelta.y) <= 4,
                      "the window followed the mouse (moved \(o.x - loneOrigin.x), \(o.y - loneOrigin.y))")
                check(app.windows.count == windowCount && lone.model.allTabs.count == 1, "no new window, the tab stayed")
            }))
            steps.append(("\(name): lone window merges", 0.8, { [self] in
                guard let lone, let window = lone.window, let second, let tab = lone.model.stripTabs.first,
                      let from = center(of: tab, in: lone), let secondWindow = second.window,
                      let target = gap(before: second.model.stripTabs[0], in: second) else { check(false, "geometry"); return }
                moved = tab
                windowCount = app.windows.count
                let targetScreen = secondWindow.convertPoint(toScreen: target)
                postDrag(in: window, from: from, inWindow: [NSPoint(x: from.x + 8, y: from.y)],
                         screen: [NSPoint(x: targetScreen.x, y: targetScreen.y - 200), targetScreen])
            }))
            steps.append(("\(name): lone window merge result", 0.1, { [self] in
                guard let moved, let second, let lone else { return }
                check(second.model.contains(moved), "the lone tab attached to the other window")
                check(!app.windows.contains { $0 === lone } && app.windows.count == windowCount - 1, "its emptied window closed")
                self.lone = nil
            }))

            addGroupSteps(name: name, tabs: { tabs })
        }

        // MARK: Brave: whole groups

        private func addGroupSteps(name: String, tabs: @escaping () -> [Tab]) {
            var groupID: UUID?
            var windowCount = 0
            steps.append(("\(name): drag a group into another window", 0.9, { [self] in
                let model = main.model
                // More tabs than the group: a whole-window group would drag the window itself.
                let members = [model.newTab(url: URL(string: "about:blank#g1"), select: false),
                               model.newTab(url: URL(string: "about:blank#g2"), select: false)]
                guard members.count == 2, let window = main.window, let second, let secondWindow = second.window else { check(false, "tabs"); return }
                let group = model.createGroup(with: members, title: "Drag", color: .blue)
                groupID = group.id
                windowCount = app.windows.count
                window.contentView?.layoutSubtreeIfNeeded()
                guard let brave = main.chrome as? BraveChrome else { return }
                let header: NSPoint
                if let f = brave.strip.frame(ofHeader: group.id) {
                    header = brave.strip.convert(NSPoint(x: f.midX, y: f.midY), to: nil)
                } else { check(false, "group header"); return }
                guard let target = gap(before: second.model.stripTabs.last!, in: second) else { return }
                let out = outward(main)
                let targetScreen = secondWindow.convertPoint(toScreen: target)
                postDrag(in: window, from: header, inWindow: [NSPoint(x: header.x + 6, y: header.y), header + out],
                         screen: [targetScreen,
                                  NSPoint(x: targetScreen.x + 3, y: targetScreen.y)])
            }))
            steps.append(("\(name): group result", 0.05, { [self] in
                guard let groupID, let second else { return }
                let group = second.model.group(id: groupID)
                check(group?.title == "Drag" && second.model.tabs(in: group!).count == 2, "the whole group moved with its name")
                check(main.model.group(id: groupID) == nil, "and left the source window")
                check(app.windows.count == windowCount, "its torn-off window closed (\(windowCount) → \(app.windows.count))")
            }))
        }

        // MARK: Arc: sidebar drags between windows and out of them

        private func addArcSteps(name: String, tabs: @escaping () -> [Tab]) {
            steps.append(("\(name): web page in the titlebar band", 1.0, { [self] in
                let tab = tabs()[2]
                main.model.select(tab)
                tab.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://drag.example/")!),
                                                       responseHTML: "<h1>Drag</h1>")
            }))
            steps.append(("\(name): page and sidebar", 0.3, { [self] in
                guard let window = main.window, let theme = window.contentView?.superview, let band = WindowDragRegion.draggableFrame(window)
                else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var pagePoints = 0, pageMoves = 0
                for x in stride(from: window.frame.width / 2, to: window.frame.width - 40, by: 40) {
                    let p = NSPoint(x: x, y: band.minY + 6)
                    guard theme.hitTest(theme.convert(p, from: nil)) is WKWebView else { continue }
                    pagePoints += 1
                    if WindowDragRegion.movesWindow(window, at: p) == true { pageMoves += 1 }
                }
                check(pagePoints > 0 && pageMoves == 0, "the top of the page is the page's, not a window handle (\(pageMoves)/\(pagePoints))")

                // Dropped on another window's sidebar, a tab moves there.
                guard let second, let arc = second.chrome as? ArcChrome else { return }
                let tab = tabs()[3]
                second.window?.contentView?.layoutSubtreeIfNeeded()
                arc.sidebar.currentSpace?.layoutRows(animated: false)
                guard let row = second.model.currentSpace.tabs.last.flatMap({ arc.sidebar.currentSpace?.row(for: $0) }),
                      let superview = row.superview else { check(false, "second sidebar"); return }
                let point = arc.sidebar.convert(NSPoint(x: row.frame.midX, y: row.frame.maxY - 4), from: superview)
                check(arc.sidebar.performDrop(tab: tab, url: nil, at: point), "drop on another window's sidebar")
                check(second.model.contains(tab) && !main.model.contains(tab), "the tab moved into that window")
                check(app.windows.contains { $0 === main }, "Arc keeps the source window")

                // Released outside every window: a new window there.
                let count = app.windows.count
                let other = tabs()[4]
                let outside = NSPoint(x: offscreenX + 3000, y: offscreenY + 300)
                TabDragSession.dropOutsideWindows(other, from: main, at: outside)
                let holder = app.windows.first { $0.model.contains(other) }
                check(app.windows.count == count + 1 && holder !== main && holder != nil, "a tab dropped outside the windows opens a new one")
                check(holder?.window?.frame.contains(outside) == true, "where it was dropped")
                // Dropped over a window: nothing (the sidebar or page took it, or it was cancelled).
                let inside = main.window.map { $0.frame.origin + NSPoint(x: 600, y: 300) } ?? .zero
                let stays = tabs()[0]
                TabDragSession.dropOutsideWindows(stays, from: main, at: inside)
                check(main.model.contains(stays), "released over a window, the tab stays")
            }))
        }
    }
}

private func + (a: NSPoint, b: NSPoint) -> NSPoint { NSPoint(x: a.x + b.x, y: a.y + b.y) }
#endif
