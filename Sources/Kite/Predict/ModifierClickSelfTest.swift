#if DEBUG
import AppKit
import WebKit

/// Self-test of the modifier clicks that open a link outside the tab strip, and their preloading:
/// ⇧-click opens a Peek, ⌘⌥-click a little window (UI/Shared/LittleWindow.swift), ⌘-click still a
/// background tab. A page loaded ahead of time (hover, or the press of that very click) is taken
/// over by the Peek and the little window: one request in all, the same web view. "Open as tab"
/// keeps that web view. Also: Efficiency loads nothing ahead, a private window's link opens a
/// private little window with nothing preloaded, the setting for links from other apps, and the
/// little window never reaches a display, focus or the session.
///
/// Run invisibly (debug app bundle, own data dir; pages from a loopback server):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteMuteAll YES -KiteModifierClickSelfTest YES
/// `-KiteLittleWindowShots <folder>` also saves the little window (light and dark) as PNGs.
/// Prints "MODIFIER CLICK SELFTEST: n passed, m failed"; exits 0 only when nothing failed.
@MainActor
enum ModifierClickSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteModifierClickSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Predict.ignoresNetwork = true
        let runner = Runner(app)
        let finish = { (reason: String?) in
            if let reason { runner.check(false, reason) }
            print("MODIFIER CLICK SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { MainActor.assumeIsolated { finish("timed out") } }
        Task { @MainActor in
            await runner.run()
            finish(nil)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        var server: SelfTestHTTPServer!
        var port: UInt16 = 0
        var preloader: Preloader { Preloader.shared }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
        func hits(_ path: String) -> Int { server.hits(path) }

        func js(_ webView: WKWebView?, _ script: String) async -> Any? {
            guard let webView else { return nil }
            return await withCheckedContinuation { done in
                webView.evaluateJavaScript(script) { value, _ in done.resume(returning: value) }
            }
        }

        func loaded(_ tab: Tab, _ path: String, timeout: Double = 5) async -> Bool {
            await until(timeout) { tab.webView?.url?.path == path && tab.webView?.isLoading == false }
        }

        /// Paths of the fixture's links, top to bottom (30 pt rows from y 20).
        nonisolated static let links = ["/peek-hover", "/peek-press", "/little-hover", "/little-press", "/tab",
                                        "/little-plain", "/little-private", "/blank", "/middle"]

        nonisolated static func route(_ path: String) -> SelfTestHTTPServer.Response {
            var response = SelfTestHTTPServer.Response()
            let name = String(path.split(separator: "?").first ?? "")
            if name == "/links" {
                var body = "<!doctype html><title>links</title><body style='margin:0;height:2000px'>"
                body += "<script>sessionStorage.setItem('test', 'carried')</script>"
                for (index, link) in links.enumerated() {
                    let target = link == "/blank" ? "target='_blank' rel='noopener'" : ""
                    body += "<a href='\(link)' \(target) style='position:absolute;left:20px;top:\(20 + index * 50)px;width:240px;height:30px;display:block'>\(link)</a>"
                }
                response.body = Data(body.utf8)
            } else {
                response.body = Data(("""
                    <!doctype html><title>\(name)</title>
                    <script>window.firstValue = sessionStorage.getItem('test')</script>
                    <body style='font:15px -apple-system;margin:24px'><h1>\(name)</h1><p>Loaded once.</p>
                    """).utf8)
                response.delay = 0.1
            }
            return response
        }

        func run() async {
            server = try? SelfTestHTTPServer(route: Self.route)
            guard let server else { check(false, "test server"); return }
            port = await server.start()
            defer { server.stop() }
            Preferences.shared.performanceMode = .performance
            guard Predict.allowed else { check(false, "Predict.allowed in Performance (Low Power Mode or a hot Mac stops it)"); return }
            preloader.timings.rateLimit = 10_000
            preloader.timings.siteLimit = 10_000
            preloader.timings.pageGrace = 2
            HistoryStore.shared.recordVisit(url: url("/seed"), title: "seed")   // rule 4: http to a visited host
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tab = model.newTab(url: url("/links"))
            // A fresh Chromium profile holds its first navigation while the blocker starts.
            guard await loaded(tab, "/links", timeout: 15), let view = tab.webView else { check(false, "links page"); return }
            await sleep(0.3)
            let width = await js(view, "innerWidth") as? Double ?? 0
            // Rule 4 lets http load hidden only for a host in history: a typing guess makes the
            // Preloader look the fixture's host up once.
            preloader.preloadPages([url("/warm")], in: model, loadFirst: true, isSearch: false)
            check(await until(5) { self.hits("/warm") == 1 }, "the fixture's host is a visited one (rule 4)")
            preloader.dropAll()
            func point(_ path: String) -> CGPoint {
                let index = Self.links.firstIndex(of: path) ?? 0
                return CGPoint(x: 120, y: 35 + index * 50)
            }
            func click(_ path: String, _ flags: NSEvent.ModifierFlags) async {
                await AgentInput.testLinkClick(view, css: point(path), viewportWidth: width, flags: flags)
            }
            /// What WebKit reports for the pointer over a link: synthetic moves don't reach it in a background window.
            func hover(_ path: String) {
                if !view.isChromium { AgentInput.move(view, to: AgentInput.windowPoint(view, css: point(path), viewportWidth: width)) }
                tab.hoveredLink = url(path)
                tab.preloadableLink = url(path)
                Preconnect.hover(url(path), in: view, of: tab)
            }
            func pressOnly(_ path: String) {
                Preconnect.hover(nil, in: view, of: tab)
                tab.hoveredLink = url(path)
                tab.preloadableLink = url(path)
            }
            func hidden(_ path: String) -> WKWebView? {
                preloader.pages.first { $0.url == url(path) }?.host.webView
            }
            func hiddenLoaded(_ path: String) async -> WKWebView? {
                _ = await until(5) { hidden(path).map { !$0.isLoading && self.hits(path) == 1 } ?? false }
                return hidden(path)
            }
            let screens = NSScreen.screens.map(\.frame)
            func offDisplays(_ window: NSWindow?) -> Bool {
                guard let window else { return false }
                return !screens.contains { $0.intersects(window.frame) }
            }

            // ⇧-click: the Peek takes over the page the hover loaded.
            hover("/peek-hover")
            let peekHidden = await hiddenLoaded("/peek-hover")
            check(peekHidden != nil, "hovering a link loads its page hidden (Performance)")
            await click("/peek-hover", .shift)
            check(await until(3) { controller.peekView != nil }, "⇧-click opens a Peek")
            let peek = controller.peekView?.tab
            check(peek?.webView === peekHidden && peekHidden != nil, "…which takes over the hidden page (the same web view)")
            check(await until(3) { peek?.webView?.isLoading == false } && hits("/peek-hover") == 1, "…no second request (\(hits("/peek-hover")))")
            check(tab.webView === view && tab.url == url("/links"), "…the page the link was on stays")
            check(!preloader.pages.contains { $0.url == url("/peek-hover") }, "…and the hidden page is no longer held")
            controller.openPeekAsTab()
            check(model.selectedTab === peek && peek?.webView === peekHidden && hits("/peek-hover") == 1,
                  "Open as tab keeps the Peek's page (same web view, no reload)")
            if let peek { model.close(peek) }
            model.select(tab)
            await sleep(0.3)

            // ⇧-click with no hover: the press loads it, the click's Peek takes it over.
            pressOnly("/peek-press")
            await click("/peek-press", .shift)
            check(await until(3) { controller.peekView != nil }, "⇧-click (no hover) opens a Peek")
            let pressed = controller.peekView?.tab
            check(await until(3) { pressed?.webView?.url == self.url("/peek-press") && pressed?.webView?.isLoading == false },
                  "…its page loads")
            check(hits("/peek-press") == 1 && preloader.lastDrop == .adopted, "…from the press: one request, adopted (\(preloader.lastDrop?.rawValue ?? "-"))")
            check(await js(pressed?.webView, "window.firstValue") as? String == "carried",
                  "the page's first script sees the source tab's session storage")
            _ = await js(pressed?.webView, "sessionStorage.clear()")
            pressed?.reload()
            let reloaded = await until(4) { self.hits("/peek-press") == 2 && pressed?.webView?.isLoading == false }
            let empty = await js(pressed?.webView, "window.firstValue === null") as? Bool
            check(reloaded && empty == true, "a reload leaves cleared session storage empty")
            controller.closePeek(animated: false)
            check(await until(2) { pressed?.webView == nil }, "closing the Peek closes its page")
            await sleep(0.3)

            // ⌘⌥-click: a little window takes over the hovered page.
            hover("/little-hover")
            let littleHidden = await hiddenLoaded("/little-hover")
            check(littleHidden != nil, "hovering another link loads it hidden")
            let windowsBefore = app.windows.count
            await click("/little-hover", [.command, .option])
            check(await until(3) { LittleWindowController.all.count == 1 }, "⌘⌥-click opens a little window")
            let little = LittleWindowController.all.first
            check(little?.tab.webView === littleHidden && littleHidden != nil, "…which takes over the hidden page (the same web view)")
            check(await until(3) { little?.tab.webView?.isLoading == false } && hits("/little-hover") == 1,
                  "…no second request (\(hits("/little-hover")))")
            check(little?.tab.webView?.window === little?.window && little?.tab.webView?.window != nil, "…shown in the little window")
            check(tab.webView === view && tab.url == url("/links") && model.selectedTab === tab, "…the page the link was on stays")
            check(app.windows.count == windowsBefore && !model.allTabs.contains { $0 === little?.tab },
                  "…not a browser window and not a tab (no session, no strip)")
            check(offDisplays(little?.window) && little?.window?.isKeyWindow == false && !NSApp.isActive,
                  "…off every display, not key, Kite not activated (background run)")
            check(little?.window?.minSize == LittleWindowController.minimumSize && little?.window?.frame.size == LittleWindowController.defaultSize,
                  "…1200 × 800, at least 400 × 300")
            check(little?.window?.collectionBehavior.contains(.fullScreenAuxiliary) == true, "…may join a full-screen app's Space")
            check(little.map { Features.tab(for: $0.tab.webView!) === $0.tab } ?? false, "…its page's tab is found (Features.tab)")
            if let shots = LaunchArguments.string("KiteLittleWindowShots").map({ URL(fileURLWithPath: $0, isDirectory: true) }),
               let window = little?.window {
                try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
                let appearance = NSApp.appearance
                for look in [NSAppearance.Name.aqua, .darkAqua] {
                    NSApp.appearance = NSAppearance(named: look)
                    window.contentView?.needsLayout = true
                    await sleep(0.6)
                    ArcGlassSelfTest.Frame.capture(window)?.save("little-window-\(look == .aqua ? "light" : "dark")", in: shots)
                }
                window.setFrame(NSRect(origin: window.frame.origin, size: LittleWindowController.minimumSize), display: true)
                await sleep(0.6)
                ArcGlassSelfTest.Frame.capture(window)?.save("little-window-narrow", in: shots)
                NSApp.appearance = appearance
            }
            // Open as tab: the same web view moves into a tab of the window, selected.
            let movedTab = little?.tab
            little?.openAsTab()
            check(LittleWindowController.all.isEmpty && model.selectedTab === movedTab && movedTab?.webView === littleHidden,
                  "Open as tab moves the page into the window (same web view)")
            check(await until(2) { movedTab?.webView?.window === controller.window } && hits("/little-hover") == 1,
                  "…shown there without a reload")
            if let movedTab { model.close(movedTab) }
            model.select(tab)
            await sleep(0.3)

            // ⌘⌥-click with no hover: the press loads it, the little window takes it over.
            pressOnly("/little-press")
            await click("/little-press", [.command, .option])
            check(await until(3) { LittleWindowController.all.count == 1 }, "⌘⌥-click (no hover) opens a little window")
            let pressedLittle = LittleWindowController.all.first
            check(await until(3) { pressedLittle?.tab.webView?.url == self.url("/little-press") && pressedLittle?.tab.webView?.isLoading == false },
                  "…its page loads")
            check(hits("/little-press") == 1 && preloader.lastDrop == .adopted,
                  "…from the press: one request, adopted (\(preloader.lastDrop?.rawValue ?? "-"))")
            let pressedTab = pressedLittle?.tab
            pressedLittle?.close()
            check(LittleWindowController.all.isEmpty && pressedTab?.webView == nil, "closing the little window closes its page")
            await sleep(0.3)

            // ⌘-click is still a background tab.
            let tabsBefore = model.allTabs.count
            pressOnly("/tab")
            await click("/tab", .command)
            check(await until(3) { model.allTabs.count == tabsBefore + 1 } && model.selectedTab === tab
                  && controller.peekView == nil && LittleWindowController.all.isEmpty, "⌘-click: a background tab, as before")
            if let opened = model.allTabs.last(where: { $0 !== tab }) {
                check(await loaded(opened, "/tab") && hits("/tab") == 1, "…one request including the press preload")
                model.close(opened)
            }
            await sleep(0.3)

            // A new tab keeps the loaded page and has no history or handle back to its source.
            if let chromium = view as? ChromiumWebView {
                for path in ["/blank", "/middle"] {
                    hover(path)
                    let ready = await hiddenLoaded(path)
                    let background = path == "/middle"
                    await chromium.testPointer(at: point(path), button: background ? "middle" : "left")
                    _ = await until(4) { model.allTabs.count == tabsBefore + 1 }
                    guard let opened = model.allTabs.first(where: { $0 !== tab }) else { check(false, "\(path) opens a tab"); continue }
                    let finished = await loaded(opened, path)
                    check(finished && opened.webView === ready && hits(path) == 1, "\(path) reuses the loaded page in a new tab")
                    check(model.selectedTab === (background ? tab : opened), "the new tab opens in the right place")
                    let detached = await js(opened.webView, "window.opener === null") as? Bool
                    check(detached == true && !opened.canGoBack, "the new tab has no opener or inherited Back history")
                    model.close(opened)
                }
            }

            // Efficiency: nothing loads ahead of time; the little window loads the page itself.
            Preferences.shared.performanceMode = .efficiency
            hover("/little-plain")
            await sleep(0.4)
            check(hits("/little-plain") == 0 && preloader.pages.isEmpty, "Efficiency: hovering loads nothing ahead of time")
            await click("/little-plain", [.command, .option])
            let plain = await until(3) { LittleWindowController.all.count == 1 } ? LittleWindowController.all.first : nil
            check(await until(3) { plain?.tab.webView?.url == self.url("/little-plain") && plain?.tab.webView?.isLoading == false }
                  && hits("/little-plain") == 1, "…⌘⌥-click opens it in a little window all the same")
            plain?.close()
            Preferences.shared.performanceMode = .performance
            Preconnect.hover(nil, in: view, of: tab)

            // A private window: a private little window, nothing preloaded.
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            let privateTab = privateModel.newTab(url: url("/links"))
            if await loaded(privateTab, "/links"), let privateView = privateTab.webView {
                await sleep(0.3)
                let target = point("/little-private")
                if !privateView.isChromium { AgentInput.move(privateView, to: AgentInput.windowPoint(privateView, css: target, viewportWidth: width)) }
                privateTab.hoveredLink = url("/little-private")
                privateTab.preloadableLink = url("/little-private")
                Preconnect.hover(url("/little-private"), in: privateView, of: privateTab)
                await sleep(0.3)
                check(hits("/little-private") == 0, "private window: hovering loads nothing ahead of time")
                await AgentInput.testLinkClick(privateView, css: target, viewportWidth: width, flags: [.command, .option])
                let privateLittle = await until(3) { LittleWindowController.all.count == 1 } ? LittleWindowController.all.first : nil
                check(privateLittle?.tab.isPrivate == true && privateLittle?.model === privateModel,
                      "…⌘⌥-click opens a private little window for that window")
                check(await until(3) { privateLittle?.tab.webView?.isLoading == false } && hits("/little-private") == 1, "…its page loads once")
                privateLittle?.close()
                Preconnect.hover(nil, in: privateView, of: privateTab)
            } else {
                check(false, "private links page")
            }
            privateController.window?.close()

            // Links from other apps: a tab by default, a little window with the setting on.
            let external = url("/external")
            func allTabs() -> [Tab] { app.windows.flatMap(\.model.allTabs) }
            let before = allTabs().count
            app.openExternal(external)
            check(allTabs().count == before + 1 && LittleWindowController.all.isEmpty, "a link from another app: a tab (setting off, the default)")
            for window in app.windows { if let opened = window.model.allTabs.last(where: { $0.url == external }) { window.model.close(opened) } }
            check(SettingsStore.set(LittleWindowController.externalLinksKey, true), "setting: open links from other apps in a little window")
            let windows = app.windows.count
            app.openExternal(external)
            let externalLittle = LittleWindowController.all.first
            check(externalLittle != nil && allTabs().count == before && app.windows.count == windows,
                  "…then it opens in a little window, no tab")
            check(offDisplays(externalLittle?.window) && !NSApp.isActive, "…off every display, Kite not activated (background run)")
            check(await until(3) { externalLittle?.tab.webView?.url == external && externalLittle?.tab.webView?.isLoading == false }, "…its page loads")
            externalLittle?.close()
            _ = SettingsStore.set(LittleWindowController.externalLinksKey, false)
            check(UserDefaults.standard.string(forKey: LittleWindowController.frameKey) == nil,
                  "a background run never stores an off-screen frame")
            controller.window?.close()
            preloader.dropAll()
        }
    }
}
#endif
