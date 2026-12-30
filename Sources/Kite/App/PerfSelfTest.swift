#if DEBUG
import AppKit
import StackCapture
import WebKit

/// Debug-only checks for the performance work: browser shortcuts skip the page
/// (reserved, in every preset), lazy session restore, tab sleep with transparent
/// reload, the memory-pressure handler, a preset switch keeping web views, connection
/// warming (Preconnect) and the WebKit SPI it relies on.
///
/// Run invisibly (debug app bundle, own profile):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KitePerfSelfTest YES
/// Prints "PERF SELFTEST: n passed, m failed" and quits.
@MainActor
enum PerfSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePerfSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("PERF SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var log: [String] = []
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func waitLoaded(_ tab: Tab, _ timeout: Double = 8) async {
            let end = Date().addingTimeInterval(timeout)
            await sleep(0.2)
            while Date() < end, tab.webView?.isLoading ?? true { await sleep(0.05) }
        }

        func run() async {
            windowMenu()
            reservedShortcuts()
            await freezes()
            await lazyRestore()
            await sleepAndReload()
            await presetSwitchKeepsPages()
            await longTabList()
            await longTabStrip()
            await spareWebView()
            preconnect()
            await preconnectOnFirstLoad()
            await historySearch()
            bundledPages()
            await favicons()
            await navigationPaint()
            await launchWarmup()
        }

        /// The main-thread watchdog's arithmetic (it runs in normal launches only): what a block
        /// sent every 250 ms since `start` would have waited.
        func freezes() async {
            func waited(_ from: UInt64, _ to: UInt64) -> Int? {
                HealthMonitor.freeze(from: from * 1_000_000, to: to * 1_000_000, start: 10_000_000_000)
            }
            check(waited(10_010, 10_090) == nil && waited(10_010, 10_240) == nil, "watchdog: no freeze between two probes")
            check(waited(10_240, 10_300) == nil && waited(10_200, 10_360) == 110, "…a short one counts from the probe in it")
            check(waited(10_250, 11_500) == 1250 && waited(10_251, 11_500) == 1000, "…a long one once, from the first probe")
            check(waited(9_000, 9_900) == nil && waited(9_000, 10_200) == 200, "…nothing before it starts")
            let health = HealthMonitor.shared
            if !health.isSavePending {
                let start = health.countersForTesting.activeMinutes
                while health.countersForTesting.activeMinutes % 10 != 9 { health.countActiveMinute() }
                check(!health.isSavePending, "active minutes alone don't rewrite the health file")
                health.countActiveMinute()
                check(health.isSavePending && health.countersForTesting.activeMinutes > start, "…ten of them do")
            }
            // In front without a break since the last activation: the daily report counts those minutes too.
            let minutes = health.countersForTesting.activeMinutes
            health.activeSinceForTesting(150)
            let reported = health.summaryDictionary()["activeMinutes"] as? Int
            check(reported == minutes + 2 && health.countersForTesting.activeMinutes == minutes + 2,
                  "the report counts the minutes Kite is still in front (\(reported.map(String.init) ?? "-"), was \(minutes))")
            // The real one, on this run loop: a block that hogs the main thread is found, rest is not.
            let found = await HealthMonitor.shared.freezes {
                await sleep(0.7)
                DispatchQueue.main.async { Thread.sleep(forTimeInterval: 0.8) }
                await sleep(1)
            }
            check(found.contains { (540...1200).contains($0) }, "a main thread blocked for 0.8 s is one freeze (\(found) ms)")
            // That freeze armed the recorder: a long one now leaves the main thread's stack. One in which
            // the main thread holds malloc's locks must end like any other (the recorder waits for them).
            let long = await HealthMonitor.shared.freezes {
                DispatchQueue.main.async { kite_test_stuck(4, 0) }
                await sleep(1.5)
                DispatchQueue.main.async { kite_test_stuck(3, 1) }
                await sleep(1.5)
            }
            let stacks = FreezeRecorder.read()
            check(long.filter { $0 >= 2500 }.count == 2 && stacks.contains { $0.stack.contains { $0.contains("kite_test_stuck") } && (2000...4000).contains($0.ms) },
                  "a freeze over 2 s leaves the main thread's stack (\(stacks.count): \(stacks.first?.stack.prefix(4).joined(separator: " < ") ?? "none"))")
            check(stacks.allSatisfy { $0.stack.allSatisfy { !$0.contains("/") } }, "…image and symbol names only, no paths")
            // Throttled by macOS (App Nap, here its lowest priority): counted apart.
            let before = HealthMonitor.shared.countersForTesting
            setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG)
            let napped = HealthMonitor.isNapped()
            HealthMonitor.shared.recordFreeze(durationMs: 5000)
            setpriority(PRIO_DARWIN_PROCESS, 0, 0)
            let after = HealthMonitor.shared.countersForTesting
            check(napped && !HealthMonitor.isNapped(), "the throttled main thread is recognised, and only it")
            check(after.freezes1000ms == before.freezes1000ms && after.maxFreezeMs == before.maxFreezeMs && after.freezesNapped == (before.freezesNapped ?? 0) + 1,
                  "a freeze while throttled isn't counted as one the user saw")
        }

        // MARK: Navigation and first paint

        /// ⌘-clicked links load in the background; a page with nothing painted yet appears
        /// without a blank page in between (the view on screen stays until it painted); the
        /// pointer resting on a sleeping tab starts its web content process.
        func navigationPaint() async {
            guard let server = try? SelfTestHTTPServer(route: { path in
                var response = SelfTestHTTPServer.Response()
                let color = path == "/front" ? "#123" : "#b63"
                response.body = Data("<!doctype html><title>\(path)</title><body style='background:\(color)'><h1>\(path)</h1>".utf8)
                if path.hasPrefix("/slow") { response.delay = 0.7 }
                return response
            }) else { check(false, "navigation: test server"); return }
            let port = await server.start()
            defer { server.stop() }
            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
                let end = Date().addingTimeInterval(timeout)
                while Date() < end { if condition() { return true }; await sleep(0.02) }
                return condition()
            }
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let container = controller.webContainer
            let front = model.newTab(url: url("/front"))
            await waitLoaded(front)
            guard let frontView = front.webView else { check(false, "navigation: front page"); return }

            // ⌘-click: the background tab loads now, at the page area's size.
            let background = model.newTab(url: url("/background"), select: false, after: front)
            background.loadInBackground(size: frontView.bounds.size)
            check(background.isLive && background.webView?.bounds.size == frontView.bounds.size,
                  "a ⌘-clicked tab gets its web view at once, at the page's size (\(background.webView?.bounds.size ?? .zero))")
            check(await until(5) { server.hits("/background") == 1 && background.webView?.isLoading == false },
                  "…and loads while in the background (\(server.hits("/background")) requests)")
            check(model.selectedTab === front, "…without being selected")
            model.select(background)
            check(container.pageView === background.webView, "selecting it shows its web view")
            check(await until(1) { !container.isCovered }, "…the previous page goes once it is on screen")
            check(background.hasBeenPresented, "…and it counts as presented")
            model.select(front)
            check(container.pageView === front.webView && !container.isCovered && background.webView?.superview == nil,
                  "a live tab replaces the outgoing page immediately")
            let expected = ArcRGB(1.0 / 15, 2.0 / 15, 3.0 / 15)
            let colors = container.switchFrame.flatMap { ArcPageInk.rows(of: $0, count: 3) }
            check(colors?.allSatisfy { $0.near(expected) } == true,
                  "the returning tab shows its own pixels during reattachment (\(String(describing: colors)))")
            check(await until(1) { container.switchFrame == nil } && container.pageView === front.webView,
                  "…and removes the still once the live frame commits")

            // With the side panel open the page comes back at the size it had, not at the full width first.
            let panel = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            container.sidePanel = panel
            container.layoutSubtreeIfNeeded()
            model.select(background)
            container.layoutSubtreeIfNeeded()
            let beside = NSRect(x: 300, y: 0, width: container.bounds.width - 300, height: container.bounds.height)
            check(background.webView?.frame == beside, "the side panel leaves the page its place (\(background.webView?.frame ?? .zero))")
            front.webView?.frame = beside   // as if it had been shown beside the panel before
            var sizes: [NSSize] = []
            let resized = front.webView?.observe(\.frame, options: .new) { view, _ in MainActor.assumeIsolated { sizes.append(view.frame.size) } }
            model.select(front)
            container.layoutSubtreeIfNeeded()
            resized?.invalidate()
            check(front.webView?.frame == beside && sizes.allSatisfy { $0 == beside.size }, "…and a switch never resizes the page (\(sizes))")
            container.sidePanel = nil
            container.layoutSubtreeIfNeeded()

            // Hovering a live hidden tab temporarily unsuspends its process without showing it, then re-suspends on exit.
            Preconnect.hoverTab(background, in: model)
            check(background.webView?.window == nil && background.webView?.configuration.preferences.hiddenPagePolicy == HiddenPagePolicy.none,
                  "hovering a live hidden tab warms its suspended process without changing visibility")
            Preconnect.endTabHover(background)
            check(background.webView?.configuration.preferences.hiddenPagePolicy == .suspend,
                  "…and re-suspends it as soon as the pointer leaves")

            // The outgoing page is never visible under another tab's address.
            let sleeper = model.newTab(url: url("/slow-sleeper"), select: false)   // as restored, or asleep
            model.select(sleeper)
            check(container.isCovered && !container.subviews.contains(frontView), "a sleeping tab removes the previous page immediately")
            await sleep(0.4)
            check(container.isCovered, "…then an empty page in the page color until it painted")
            check(await until(3) { !container.isCovered } && container.pageView === sleeper.webView, "…and then the page alone")
            model.select(front)

            // Typed on the new tab page: the page stays until the new one painted.
            let blank = model.newTab(url: nil)
            if controller.chrome.newTabPage(for: blank) != nil {
                let ntp = container.pageView
                controller.open(url("/slow-typed"))
                check(container.isCovered && ntp.map { container.subviews.contains($0) } == true,
                      "typed on the new tab page: it stays up while the page loads")
                await sleep(0.4)
                check(container.isCovered, "…longer than a tab switch would")
                check(await until(3) { !container.isCovered }, "…and goes once the page painted")
                check(container.pageView === blank.webView, "…leaving the page")
            }
            model.close(blank)
            await sleep(0.2)

            // Hovering a sleeping tab starts a web content process (the spare) for it.
            WebEngine.shared.dropSpareWebView()
            background.discard()
            check(!background.isLive, "a slept tab has no web view")
            Preconnect.hoverTab(background, in: model)
            check(await until(1) { WebEngine.shared.hasSpareWebView }, "the pointer resting on a sleeping tab readies a web process")
            Preconnect.hoverTab(nil, in: nil)
            model.select(background)
            check(!WebEngine.shared.hasSpareWebView && background.isLive, "…which the tab takes when selected")
            check(await until(5) { background.webView?.url?.path == "/background" && background.webView?.isLoading == false },
                  "…and its page comes back (\(background.webView?.url?.path ?? "-"))")
            check(background.webView?.backForwardList.backList.isEmpty == true, "…with no about:blank in its back list")
            WebEngine.shared.dropSpareWebView()
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            let privateTab = privateModel.newTab(url: url("/private"), select: false)
            Preconnect.hoverTab(privateTab, in: privateModel)
            await sleep(0.3)
            check(!WebEngine.shared.hasSpareWebView, "…never in a private window")
            Preconnect.hoverTab(nil, in: nil)
            privateController.window?.close()
            controller.window?.close()
            await sleep(0.3)
        }

        // MARK: Launch warm-up

        /// The chrome's symbol masks can be drawn on another core at launch (LaunchWarmup):
        /// such a mask must be the very same bitmap the main thread draws, and the masks this
        /// launch used are saved for the next one.
        func launchWarmup() async {
            func bytes(_ image: CGImage?) -> Data? { image?.dataProvider?.data as Data? }
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            var identical = 0, compared = 0
            for (name, size, weight) in [("plus", CGFloat(14), NSFont.Weight.medium), ("sidebar.left", 15, .regular),
                                         ("arrow.clockwise", 13, .semibold), ("xmark", 9, .bold)] {
                guard let image = SymbolImages.symbol(name, size: size, weight: weight) else { continue }
                let main = SymbolImages.render(image.size, scale: scale) { image.draw(in: NSRect(origin: .zero, size: image.size)) }
                let background = await Task.detached { () -> LaunchWarmup.Mask? in
                    guard let image = SymbolImages.makeSymbol(name, size: size, weight: weight),
                          let mask = SymbolImages.render(image.size, scale: scale, { image.draw(in: NSRect(origin: .zero, size: image.size)) })
                    else { return nil }
                    return LaunchWarmup.Mask(image: mask, size: image.size)
                }.value
                compared += 1
                if let main, let background, background.size == image.size, background.image.width == main.width,
                   background.image.height == main.height, bytes(background.image) == bytes(main) { identical += 1 }
            }
            check(compared == 4 && identical == compared, "launch warm-up: a symbol mask drawn off the main thread is the main thread's bitmap (\(identical)/\(compared))")
            let recorded = LaunchWarmup.recordedCountForTesting
            check(recorded > 0, "launch warm-up: the chrome's symbol masks are recorded for the next launch (\(recorded))")
            LaunchWarmup.finish(sync: true)
            let saved = LaunchWarmup.savedKeysForTesting()
            check(saved.count == recorded, "launch warm-up: they are saved at quit (\(saved.count) in \(LaunchWarmup.fileURLForTesting.lastPathComponent))")
        }

        // MARK: Favicons

        /// Icons are stored as raw pixels (nothing to decode at launch); an older PNG is
        /// still shown and becomes a raw file.
        func favicons() async {
            let store = FaviconStore.shared, folder = store.folderForTesting
            func solid(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, size: Int) -> CGImage {
                let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: size, height: size))
                return context.makeImage()!
            }
            func firstPixel(_ image: NSImage?) -> [UInt8] {
                guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = FaviconStore.rawPixels(of: cg) else { return [] }
                return Array(data.prefix(4))
            }
            let pixels = FaviconStore.rawPixels(of: solid(1, 0, 0, size: 64))
            check(pixels?.count == FaviconStore.rawByteCount && pixels.map { Array($0.prefix(4)) } == [255, 0, 0, 255],
                  "favicons: an icon is stored as 32×32 raw pixels (\(pixels?.count ?? 0) bytes)")
            let image = pixels.flatMap(FaviconStore.image(rawPixels:))
            check(image?.size == NSSize(width: 16, height: 16) && firstPixel(image) == [255, 0, 0, 255], "favicons: raw pixels come back as a 16 pt image")
            check(FaviconStore.image(rawPixels: Data(count: 100)) == nil, "favicons: a file of the wrong size is not an icon")

            // A raw file on disk is found.
            try? pixels?.write(to: folder.appendingPathComponent("raw.kitefavicon.example.rgba"))
            store.trimMemory()
            check(firstPixel(store.cachedIcon(for: URL(string: "https://raw.kitefavicon.example/x"))) == [255, 0, 0, 255], "favicons: a stored icon is read from disk")
            check(store.cachedIcon(for: URL(string: "https://missing.kitefavicon.example/")) == nil, "favicons: no file, no icon")

            // A PNG from an older version: shown, then rewritten as raw pixels.
            let png = folder.appendingPathComponent("old.kitefavicon.example.png"), raw = folder.appendingPathComponent("old.kitefavicon.example.rgba")
            try? NSBitmapImageRep(cgImage: solid(0, 0, 1, size: 32)).representation(using: .png, properties: [:])?.write(to: png)
            store.trimMemory()
            let legacy = store.cachedIcon(for: URL(string: "https://old.kitefavicon.example/"))
            check(legacy?.size == NSSize(width: 16, height: 16) && firstPixel(legacy) == [0, 0, 255, 255], "favicons: an older PNG icon is still shown")
            let end = Date().addingTimeInterval(3)
            while Date() < end, FileManager.default.fileExists(atPath: png.path) { await sleep(0.05) }
            check(!FileManager.default.fileExists(atPath: png.path) && ((try? Data(contentsOf: raw))?.count ?? 0) == FaviconStore.rawByteCount,
                  "favicons: the PNG was replaced by a raw file")
            store.trimMemory()
            check(firstPixel(store.cachedIcon(for: URL(string: "https://old.kitefavicon.example/"))) == [0, 0, 255, 255], "favicons: the converted icon reads back the same")
            for name in ["raw.kitefavicon.example.rgba", "old.kitefavicon.example.rgba"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            store.trimMemory()
        }

        // MARK: History suggestions

        func search(_ text: String) async -> [HistoryStore.Entry] {
            await withCheckedContinuation { continuation in
                HistoryStore.shared.search(text, limit: 5) { continuation.resume(returning: $0) }
            }
        }

        /// Suggestions: sites whose host starts with the text come first, by frecency (found
        /// through the host index when they fill the list), then matches anywhere in the URL
        /// or title; and a search replaced by a newer one never reports.
        func historySearch() async {
            let now = Date().timeIntervalSince1970
            var visits: [BrowserImport.Visit] = []
            for index in 0..<8 {   // more visits = higher rank
                visits.append(.init(url: "https://kiteperf\(index).example/page", title: "Site \(index)", count: 10 + index, last: now - 3600))
            }
            visits.append(.init(url: "https://www.kiteperfwww.example/", title: "With www", count: 50, last: now - 3600))
            visits.append(.init(url: "https://other.example/kiteperf-in-path", title: "In the path", count: 99, last: now - 60))
            visits.append(.init(url: "https://titles.example/a", title: "Has kitewordintitle here", count: 3, last: now - 60))
            visits.append(.init(url: "https://UPPER.example/Kiteperfcase", title: "", count: 1, last: now - 60))
            for index in 0..<3000 {
                visits.append(.init(url: "https://filler\(index % 400).example/p/\(index)", title: "Filler page \(index)", count: 1 + index % 7, last: now - Double(index) * 60))
            }
            let written = HistoryWriter(file: AppPaths.support.appendingPathComponent("History.sqlite")).write(visits)
            check(written == visits.count, "history: \(written) of \(visits.count) test visits written")

            let hosts = await search("kiteperf")
            check(hosts.map { $0.url.host ?? "" } == ["www.kiteperfwww.example", "kiteperf7.example", "kiteperf6.example", "kiteperf5.example", "kiteperf4.example"],
                  "history: host matches (with and without www.) come first, most visited first (\(hosts.map { $0.url.host ?? "" }))")
            let mixed = await search("kiteperfw")
            check(mixed.first?.url.host == "www.kiteperfwww.example" && mixed.count == 1, "history: fewer host matches than the limit fall through to the full search (\(mixed.count))")
            let path = await search("kiteperf-in")
            check(path.map(\.url.absoluteString) == ["https://other.example/kiteperf-in-path"], "history: text anywhere in the URL matches")
            let title = await search("KiteWordInTitle")
            check(title.map(\.title) == ["Has kitewordintitle here"], "history: titles match, whatever the case")
            let upper = await search("kiteperfcase")
            check(upper.count == 1, "history: URL matches ignore case")
            let literal = await search("kiteperf_in")
            let percent = await search("%")
            check(literal.isEmpty && percent.allSatisfy { $0.url.absoluteString.contains("%") || $0.title.contains("%") },
                  "history: _ and % are literal characters, not wildcards")
            let host = await search("upper.ex")
            check(host.first?.url.host?.lowercased() == "upper.example", "history: a host typed in lower case finds it")

            // Refining a complete result must account for both writers and literal wildcards.
            let marker = "KiteTest%_\\"
            let empty = await search(marker)
            let imported = BrowserImport.Visit(url: "https://imported.example/", title: marker + "café", count: 2, last: now)
            _ = HistoryWriter(file: AppPaths.support.appendingPathComponent("History.sqlite")).write([imported])
            let one = await search(marker + "c")
            let local = URL(string: "https://local.example/")!
            HistoryStore.shared.recordVisit(url: local, title: marker + "camera")
            let two = await search(marker + "ca")
            let refined = await search(marker + "café")
            let back = await search(marker + "ca")
            HistoryStore.shared.delete(url: local.absoluteString)
            let deleted = await search(marker + "cam")
            check(empty.isEmpty && one.map(\.title) == [imported.title] && two.count == 2 &&
                  refined.map(\.title) == [imported.title] && back.count == 2 && deleted.isEmpty,
                  "history: a longer query, backspace, import, visit and delete all see the right rows")
            let full = await search("filler page")
            let omitted = await search("filler page 2987")
            check(full.count == 5 && omitted.map(\.title) == ["Filler page 2987"],
                  "history: refining a full list can find a match outside the original top five")

            // 300 searches at once: the last one reports, most of the others are skipped.
            final class Counter: @unchecked Sendable { let lock = NSLock(); var count = 0; var last = false }
            let counter = Counter()
            for index in 0..<300 {
                HistoryStore.shared.search("filler page \(index)", limit: 5) { _ in
                    counter.lock.lock(); counter.count += 1; if index == 299 { counter.last = true }; counter.lock.unlock()
                }
            }
            let end = Date().addingTimeInterval(5)
            while Date() < end, !counter.last { await sleep(0.02) }
            await sleep(0.2)
            check(counter.last && counter.count < 300, "history: a newer search replaces the ones before it (\(counter.count) of 300 reported, the last one did)")
            let after = await search("kiteperf7")
            check(after.count == 1, "history: searching works after superseded searches")
        }

        // MARK: Bundled pages

        func bundledPages() {
            let folder = Bundle.main.resourceURL?.appendingPathComponent("Pages")
            let packed = folder.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("kite.css.lzfse").path) } ?? false
            let css = BundledPages.data("kite.css").map { String(decoding: $0, as: UTF8.self) } ?? ""
            check(css.contains("{") && css.count > 5000, "bundled pages: kite.css reads (\(packed ? "stored compressed" : "stored plain"), \(css.count) characters)")
            check(FeatureWorld.script("reader/Readability.js")?.contains("Readability") == true, "bundled pages: the reader script reads")
            check(BundledPages.data("../Info.plist") == nil && BundledPages.data("kite.css.lzfse") == nil && BundledPages.data("nope.html") == nil,
                  "bundled pages: nothing outside Pages, no raw compressed files, no missing files")
        }

        /// The main menu is installed after the first window (AppDelegate): a window opened before it must
        /// still be listed. Test windows are excluded from the Window menu (`AppDelegate.openWindow` in
        /// background mode), so here only the rule is checked (every listable window listed, no test window);
        /// a normal launch, where the first window is listed, is `RealLaunchProbe`'s ("the Window menu lists it").
        func windowMenu() {
            let titles = NSApp.windowsMenu?.items.map(\.title) ?? []
            let windows = app.windows.compactMap(\.window)
            let listable = windows.filter { !$0.isExcludedFromWindowsMenu && $0.isVisible }
            let excluded = windows.filter(\.isExcludedFromWindowsMenu)
            check((NSApp.mainMenu?.items.count ?? 0) > 3 && NSApp.mainMenu?.items.first?.submenu?.items.contains { $0.keyEquivalent == "q" } == true, "the real main menu is installed (has Quit), not AppKit's placeholder")
            check(listable.allSatisfy { titles.contains($0.title) },
                  "the Window menu lists the windows opened before the menu (\(listable.map(\.title)) in \(titles))")
            check(!excluded.isEmpty && !excluded.contains { !$0.title.isEmpty && titles.contains($0.title) },
                  "…and never a test window (\(excluded.count) off-screen, menu \(titles))")
            // Test windows must never show on the user's screen, not even an edge.
            let screens = NSScreen.screens.map(\.frame)
            let shown = NSApp.windows.filter { $0.isVisible && screens.contains(where: $0.frame.intersects) }
            check(AgentHeadless.capturable || shown.isEmpty, "test windows are fully off-screen (\(shown.map { "\(type(of: $0)) \($0.frame)" }))")
            if let window = app.windows.first?.window {
                let before = window.frame
                window.setFrame(NSRect(x: 100, y: 100, width: 800, height: 600), display: false)
                check(AgentHeadless.capturable || !screens.contains(where: window.frame.intersects), "a test window moved onto a screen stays off-screen (\(window.frame))")
                window.setFrame(before, display: false)
            }
        }

        // MARK: Shortcuts

        func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters,
                             isARepeat: false, keyCode: 0)!
        }

        func reservedShortcuts() {
            let initial = Preferences.shared.interface
            let webView = KiteWebView(frame: .zero, configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
            for preset in Interface.allCases {
                Preferences.shared.interface = preset   // PresetKeys follow the preset
                let name = preset.rawValue
                for (characters, modifiers, label) in [("t", NSEvent.ModifierFlags.command, "⌘T"), ("w", [.command], "⌘W"),
                                                       ("t", [.command, .shift], "⇧⌘T"), ("n", [.command], "⌘N"),
                                                       ("1", [.command], "⌘1"), ("9", [.command], "⌘9")] {
                    check(KiteWebView.isReservedShortcut(key(characters, modifiers)), "\(name): \(label) goes to the browser, not the page")
                }
                check(!webView.performKeyEquivalent(with: key("w", [.command])), "\(name): web view declines ⌘W (menu handles it)")
                // ⌃Tab / ⌃⇧Tab: next / previous tab in the tab-strip presets (Arc's ⌃Tab switcher is
                // handled by the window before any view: BrowserWindowController.handleSharedKeyEquivalent).
                if !preset.isSidebarStyle {
                    check(KiteWebView.isReservedShortcut(key("\t", [.control])), "\(name): ⌃Tab goes to the browser")
                    check(KiteWebView.isReservedShortcut(key("\t", [.control, .shift])), "\(name): ⌃⇧Tab goes to the browser")
                }
                for (characters, modifiers, label) in [("k", NSEvent.ModifierFlags.command, "⌘K"), ("l", [.command], "⌘L"),
                                                       ("f", [.command], "⌘F"), ("[", [.command], "⌘["), ("c", [.command], "⌘C"),
                                                       ("v", [.command], "⌘V"), ("b", [.command], "⌘B"), ("t", [], "t")] {
                    check(!KiteWebView.isReservedShortcut(key(characters, modifiers)), "\(name): \(label) still reaches the page first")
                }
            }
            Preferences.shared.interface = initial
        }

        // MARK: Tabs

        func record(_ url: String, id: UUID = UUID()) -> TabRecord {
            TabRecord(id: id, kind: .normal, url: URL(string: url), homeURL: nil, title: "t", state: nil, lastActive: nil)
        }

        func lazyRestore() async {
            let pages = ["about", "history", "bookmarks", "downloads"]
            let tabs = (0..<12).map { record("kite://\(pages[$0 % pages.count])") }
            let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: SpaceTheme.default, pinned: [], tabs: tabs,
                                    selected: tabs[5].id)
            let window = WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil)
            let controller = app.openWindow(model: BrowserModel(record: window))
            await sleep(0.5)
            let live = controller.model.allTabs.filter(\.isLive)
            check(live.count == 1 && live.first?.id == tabs[5].id, "session restore: only the selected tab has a web view (\(live.count) live of 12)")
            if let tab = controller.model.allTabs.first(where: { $0.id == tabs[2].id }) {
                controller.model.select(tab)
                await waitLoaded(tab)
                check(tab.isLive && tab.webView?.url?.absoluteString == "kite://bookmarks", "a restored tab loads when selected")
            }
            check(controller.model.allTabs.filter(\.isLive).count == 2, "the previously shown tab stays live (until it sleeps)")
            controller.window?.close()
            await sleep(0.3)
        }

        func sleepAndReload() async {
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let first = model.newTab(url: URL(string: "kite://about"))
            await waitLoaded(first)
            first.load(URL(string: "kite://bookmarks")!)
            await waitLoaded(first)
            let second = model.newTab(url: URL(string: "kite://bookmarks"))
            await waitLoaded(second)
            check(first.isLive && first.canGoBack, "background tab is live with history")
            TabLifecycle.shared.sweep(olderThan: 0)
            check(!first.isLive && first.interactionState != nil, "sleeping a background tab frees its web view and keeps its history")
            check(second.isLive, "the selected tab never sleeps")
            check(first.url?.absoluteString == "kite://bookmarks", "a sleeping tab keeps its URL")
            model.select(first)
            await waitLoaded(first)
            check(first.isLive && first.webView?.url?.absoluteString == "kite://bookmarks", "selecting a sleeping tab reloads its page")
            check(first.canGoBack, "…with its back/forward list")
            // Critical memory pressure: background tabs unused for a while, at once.
            second.lastActive = Date().addingTimeInterval(-TabLifecycle.criticalPressureIdleSeconds - 60)
            TabLifecycle.shared.handleMemoryPressure(critical: true)
            check(!second.isLive && first.isLive, "critical memory pressure sleeps background tabs, not the selected one")
            controller.window?.close()
            await sleep(0.3)
        }

        func presetSwitchKeepsPages() async {
            let initial = Preferences.shared.interface
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tab = model.newTab(url: URL(string: "kite://about"))
            await waitLoaded(tab)
            let webView = tab.webView
            var navigations = 0
            let token = model.observe { event in
                if case .tab(_, .loading) = event, tab.isLoading { navigations += 1 }
            }
            for preset in Interface.allCases + [initial] {
                Preferences.shared.interface = preset
                await sleep(0.2)
            }
            model.removeObserver(token)
            check(tab.webView === webView && webView != nil, "a preset switch keeps the tab's web view")
            check(navigations == 0, "a preset switch doesn't reload pages")
            controller.window?.close()
            await sleep(0.3)
        }

        /// Vertical animates only the rows that can be seen: the others must still end up in place.
        func longTabList() async {
            let initial = Preferences.shared.interface
            Preferences.shared.interface = .arc
            defer { Preferences.shared.interface = initial }
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tabs = (0..<120).map { model.newTab(url: URL(string: "about:blank#\($0)"), select: false) }
            await sleep(0.5)
            guard let space = (controller.chrome as? ArcChrome)?.sidebar.currentSpace else { check(false, "long list: a sidebar"); return }
            func inPlace() -> Bool {
                let rows = model.currentSpace.tabs.compactMap { space.row(for: $0) }
                return rows.count == model.currentSpace.tabs.count && zip(rows, rows.dropFirst()).allSatisfy {
                    abs($1.frame.minY - $0.frame.minY - ArcMetrics.rowPitch) < 0.5
                } && rows.allSatisfy { !$0.isHidden && $0.alphaValue == 1 }
            }
            check(inPlace(), "long list: 120 rows, one under the other")
            model.close(tabs[110])
            model.newTab(url: URL(string: "about:blank#new"), select: false)
            model.close(tabs[3])
            await sleep(0.5)
            check(inPlace(), "…and still after an insert and closes, on screen and scrolled away")
            let group = model.createGroup(with: Array(model.currentSpace.tabs[60..<70]))
            await sleep(0.4)
            model.setCollapsed(group, true)
            await sleep(0.5)
            check(model.tabs(in: group).allSatisfy { space.row(for: $0)?.isHidden == true }, "…a group collapsed out of sight hides its tabs")
            model.setCollapsed(group, false)
            await sleep(0.5)
            check(model.tabs(in: group).allSatisfy { space.row(for: $0).map { !$0.isHidden && $0.alphaValue == 1 } == true },
                  "…and shows them again")

            // Only rows near the visible part hold a title, an icon and buttons.
            func labels(_ tab: Tab) -> [String] { space.row(for: tab)?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? [] }
            guard let scroll = space.subviews.compactMap({ $0 as? NSScrollView }).first, let first = model.currentSpace.tabs.first,
                  let last = model.currentSpace.tabs.last else { check(false, "long list: a scroll view"); return }
            func scrollList(to y: CGFloat) {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                controller.window?.layoutIfNeeded()
            }
            scrollList(to: 0)
            let top = pixels(space)
            check(labels(first) == [first.arcSidebarTitle] && labels(last).isEmpty,
                  "a row in view shows its title, one far down the list holds none (\(labels(first)), \(labels(last)))")
            check(space.row(for: last).map { $0.isAccessibilityElement() && $0.accessibilityValue() as? String == last.arcSidebarTitle } == true
                  && space.row(for: first)?.isAccessibilityElement() == false, "…and VoiceOver reads both")
            scrollList(to: scroll.documentView!.frame.height)
            check(labels(last) == [last.arcSidebarTitle], "scrolled to the end, the last row shows its title")
            await sleep(0.45)   // rows scrolled away let go of their content once the list rests
            check(labels(first).isEmpty, "…and once the list rests the first holds none")
            scrollList(to: 0)
            check(top != nil && pixels(space) == top, "…and back at the top the list looks as before")
            let before = labels(first)
            scrollList(to: scroll.documentView!.frame.height)
            first.load(URL(string: "kite://about")!)
            await waitLoaded(first)
            scrollList(to: 0)
            check(labels(first) == [first.arcSidebarTitle] && labels(first) != before,
                  "a title that changed out of view is right when it comes back (\(before) → \(labels(first)))")
            controller.window?.close()
            await sleep(0.3)
        }

        func pixels(_ view: NSView) -> Data? {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep.tiffRepresentation
        }

        /// Horizontal makes a tab's parts when it comes into view: none may be missing then.
        func longTabStrip() async {
            let initial = Preferences.shared.interface
            Preferences.shared.interface = .brave
            defer { Preferences.shared.interface = initial }
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tabs = (0..<150).map { model.newTab(url: URL(string: "about:blank#\($0)"), select: false) }
            model.select(tabs[0])
            await sleep(0.5)
            guard let strip = (controller.chrome as? BraveChrome)?.strip else { check(false, "long strip: a strip"); return }
            func inView() -> [BraveTabLayer] {
                model.currentSpace.tabs.compactMap { tab in
                    strip.frame(of: tab).flatMap { $0.width > 0 && $0.intersects(strip.tabsClip) ? strip.layers[tab.id] : nil }
                }
            }
            func text(_ tab: Tab) -> String? {
                func find(_ layer: CALayer) -> CATextLayer? { (layer as? CATextLayer) ?? layer.sublayers?.lazy.compactMap(find).first }
                return strip.layers[tab.id].flatMap(find)?.string as? String
            }
            let point = NSPoint(x: strip.tabsClip.midX, y: 20)
            strip.scrollTabs(by: 100_000, at: point)
            check(!inView().isEmpty && inView().allSatisfy(\.isFilled), "long strip: every tab in view is made (\(inView().count))")
            check(strip.layers[tabs[149].id]?.isFilled == false, "…and the last of 150 not yet")
            model.select(tabs[149])
            check(inView().allSatisfy(\.isFilled) && strip.layers[tabs[149].id]?.isFilled == true && strip.layers[tabs[75].id]?.isFilled == false,
                  "…a jump to the last makes it and its neighbours, not all in between")
            var complete = true, steps = 0
            while steps < 200, strip.frame(of: tabs[0]).map({ $0.minX < strip.tabsClip.minX - 1 }) == true {
                strip.scrollTabs(by: 90, at: point)
                complete = complete && inView().allSatisfy(\.isFilled)
                steps += 1
            }
            check(complete && steps > 3 && strip.layers[tabs[75].id]?.isFilled == true, "…every one that scrolls in is (\(steps) steps)")
            // A selected tab far away, a group opened out of sight, and wide tabs again.
            let group = model.createGroup(with: Array(tabs[60..<70]))
            model.setCollapsed(group, true)
            await sleep(0.3)
            model.select(tabs[20])
            check(strip.layers[tabs[20].id]?.isFilled == true && inView().allSatisfy(\.isFilled), "…a selected tab out of view too")
            model.setCollapsed(group, false)
            await sleep(0.3)
            check(inView().allSatisfy(\.isFilled), "…and a group's tabs")
            for tab in tabs[5...] { model.close(tab) }
            await sleep(0.4)
            let left = model.currentSpace.tabs
            check(left.count == 5 && left.allSatisfy { text($0) == ($0.isNewTabPage ? "New Tab" : $0.displayTitle) },
                  "tabs that get wide again show their titles (\(left.map { text($0) ?? "-" }))")
            controller.window?.close()
            await sleep(0.3)
        }

        func spareWebView() async {
            WebEngine.shared.dropSpareWebView()
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            controller.openNewTabPage()
            await sleep(0.4)
            check(!WebEngine.shared.hasSpareWebView, "an idle new tab page costs no web process")
            SuggestionEngine().query("kite", model: model, includeTabs: false) { _ in }
            await sleep(0.4)
            check(WebEngine.shared.hasSpareWebView, "typing in the address bar prepares a spare web view")
            check(WebEngine.cacheModel == 2, "WebKit runs Safari's web-browser cache model (1 GB disk cache), not WKWebView's 75 MB one (\(WebEngine.cacheModel.map(String.init) ?? "-"))")
            guard let tab = model.selectedTab else { return }
            controller.open(URL(string: "kite://about")!)
            await waitLoaded(tab)
            check(!WebEngine.shared.hasSpareWebView, "the new tab's page takes the spare")
            check(tab.webView?.url?.absoluteString == "kite://about" && !tab.canGoBack,
                  "…and loads its page with no about:blank in the back list (\(tab.webView?.url?.absoluteString ?? "-"), back \(tab.webView?.backForwardList.backList.map(\.url.absoluteString) ?? []))")
            controller.window?.close()
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            privateController.openNewTabPage()
            SuggestionEngine().query("kite", model: privateModel, includeTabs: false) { _ in }
            await sleep(0.4)
            check(!WebEngine.shared.hasSpareWebView, "private windows never get a spare")
            WebEngine.shared.prepareSpareWebView(for: model)
            await sleep(0.4)
            TabLifecycle.shared.handleMemoryPressure(critical: false)
            check(!WebEngine.shared.hasSpareWebView, "memory pressure drops the spare")
            // One process pool for every page, private ones included (a pool per tab cost each
            // tab's first page ~30 ms of main thread), and switching tabs never waits for a page.
            let pools = [WebEngine.shared.makeConfiguration(isPrivate: false), WebEngine.shared.makeConfiguration(isPrivate: true)]
                .map { $0.value(forKey: "processPool") as AnyObject? }
            check(pools[0] != nil && pools[0] === pools[1], "every web view shares one process pool")
            let waits = WebEngine.shared.makeConfiguration(isPrivate: false).value(forKey: "_waitsForPaintAfterViewDidMoveToWindow") as? Bool
            check(waits == false, "a tab coming back on screen doesn't wait for its page to paint")
            privateController.window?.close()
            await sleep(0.3)
        }

        /// A tab's first load (launch, a restored tab, a new tab) warms its connection while
        /// WebKit starts the tab's web content process; internal pages send nothing.
        func preconnectOnFirstLoad() async {
            Preconnect.resetForTesting()
            WebEngine.shared.dropSpareWebView()
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tab = model.newTab(url: URL(string: "https://kite-perf-selftest.invalid/page"))
            await sleep(0.2)
            check(tab.isLive && Preconnect.count == 1, "a tab's first load preconnects its origin (\(Preconnect.count))")
            _ = model.newTab(url: URL(string: "kite://about"))
            await sleep(0.2)
            check(Preconnect.count == 1, "a kite:// page's first load sends nothing")
            controller.window?.close()
            await sleep(0.3)
        }

        // MARK: Speculation

        func preconnect() {
            Preconnect.resetForTesting()
            let webView = WKWebView(frame: .zero, configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
            check(webView.responds(to: NSSelectorFromString("_preconnectToServer:")), "WebKit SPI -[WKWebView _preconnectToServer:] exists")
            Preconnect.hint(URL(string: "https://example.com/a"), webView: webView, predictive: false)
            Preconnect.hint(URL(string: "https://example.com/b"), webView: webView, predictive: false)
            check(Preconnect.count == 1, "one preconnect per origin within 30 s")
            Preconnect.hint(URL(string: "kite://bookmarks"), webView: webView, predictive: false)
            Preconnect.hint(URL(string: "file:///etc/hosts"), webView: webView, predictive: false)
            check(Preconnect.count == 1, "only http(s) origins are warmed")
            Preconnect.hint(URL(string: "https://example.org/"), webView: nil, predictive: false)
            Preconnect.hint(URL(string: "https://example.org/"), in: BrowserModel(isPrivate: true))
            check(Preconnect.count == 1, "nothing is sent without a web view of the window's own session")
            Preconnect.hint(URL(string: "http://example.net:8080/"), webView: webView, predictive: false)
            check(Preconnect.count == 2, "another origin is warmed")
        }
    }
}
#endif
