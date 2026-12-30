#if DEBUG
import AppKit
import WebKit

/// Debug-only checks that a Chromium tab behaves like a WebKit tab where the user sees it (docs/chromium-engine.md,
/// "Parity"): tab switching and page visibility, closing tabs, popups, JavaScript dialogs, file choosers, element
/// fullscreen, find in page, zoom, title and favicon, printing, renderer crashes, sleeping tabs, engine switches.
///
///   scripts/chromium-test.sh -KiteChromiumParitySelfTest auto
///
/// Prints "CHROMIUM PARITY SELFTEST: n passed, m failed" and quits. Everything happens in the run's off-screen
/// test window: nothing shows on screen.
@MainActor
enum ChromiumParitySelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, let base = LaunchArguments.string("KiteChromiumParitySelfTest"), let url = URL(string: base) else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app, base: url)
            await runner.run()
            print("CHROMIUM PARITY SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let base: URL
        var passed = 0, failed = 0
        init(_ app: AppDelegate, base: URL) { self.app = app; self.base = base }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }
        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.05) }
            return condition()
        }

        func untilAsync(_ timeout: Double, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.1) }
            return await condition()
        }

        /// The page's value of `expression` (nil: an exception, or no answer within `timeout`).
        func eval(_ view: ChromiumWebView, _ expression: String, timeout: TimeInterval = 5) async -> Any? {
            try? await view.evaluatePage(expression: expression, awaitPromise: true, timeout: timeout)
        }

        func page(_ name: String) -> URL { URL(string: name, relativeTo: base)!.absoluteURL }

        func loaded(_ tab: Tab, _ url: URL, timeout: Double = 15) async -> ChromiumWebView? {
            guard await until(timeout, { (tab.webView as? ChromiumWebView).map { !$0.isLoading && $0.url == url } ?? false }) else {
                note("expected \(url), got \(String(describing: tab.webView?.url)), loading \(tab.isLoading)")
                return nil
            }
            return tab.webView as? ChromiumWebView
        }

        /// The page view is in the window, sized to the tab and not hidden (what the user sees).
        func shows(_ view: ChromiumWebView) -> Bool {
            guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, let page = view.page.view else { return false }
            return page.superview === view && !page.isHiddenOrHasHiddenAncestor && page.frame.size == view.bounds.size
        }

        func run() async {
            check(EngineMode.running == .chromium, "the run is on Chromium", "running: \(EngineMode.running)")
            guard ChromiumRuntime.shared.isStarted, let window = app.windows.first else { check(false, "a window"); return }
            let started = Date()
            await tabSwitching(window)
            await freshTabs(window)
            await pageEdges(window)
            await popups(window)
            await dialogs(window)
            await fileChooser(window)
            // Chromium checks the native window's key state before granting fullscreen.
            // Use Kite's off-screen key-window support without activating the app.
            AgentHeadless.place(window)
            await fullscreenKey(window)
            await fullscreen(window)
            _ = AgentHeadless.show(window)
            await findAndZoom(window)
            await titleAndFavicon(window)
            await readerMode(window)
            await crashedPage(window)
            await printing(window)
            await contextMenus(window)
            await permissions(window)
            await developerTools(window)
            await rendererGone(window)
            await hoverCard(window)
            await sleeping(window)
            await engineSwitchTarget(window)
            note("took \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        }

        // MARK: Tabs

        /// Three tabs: the selected one shows and its page is visible to the page; the others are hidden to theirs
        /// (Chromium throttles and freezes hidden pages). Closing the tab the engine itself had in front keeps the
        /// others working.
        func tabSwitching(_ window: BrowserWindowController) async {
            let urls = [page("p.html"), page("p2.html"), page("p2.html?three")]
            let colors = [ArcRGB(0.8, 0.4, 0.2), ArcRGB(0.2, 0.6, 0.4), ArcRGB(0.2, 0.4, 0.8)]
            var tabs: [Tab] = []
            for (index, url) in urls.enumerated() {
                let tab = window.model.newTab(url: url, select: true)
                tabs.append(tab)
                guard let view = await loaded(tab, url) else { check(false, "load tab \(index + 1)"); return }
                let c = colors[index]
                _ = await eval(view, "document.documentElement.style.background = 'rgb(\(c.r*255),\(c.g*255),\(c.b*255))'")
            }
            let views = tabs.compactMap { $0.webView as? ChromiumWebView }
            check(views.count == 3, "tabs: three Chromium tabs", "\(views.count)")
            guard views.count == 3 else { return }
            for (index, tab) in tabs.enumerated() {
                let start = Date()
                window.model.select(tab)
                let shown = await until(3) { self.shows(views[index]) }
                let visible = await untilAsync(3) { (await self.eval(views[index], "document.visibilityState", timeout: 1) as? String) == "visible" }
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                check(shown, "tabs: tab \(index + 1) shows when selected", views[index].subviews.map { "\(type(of: $0)) hidden \($0.isHidden)" }.joined(separator: "; "))
                check(visible, "tabs: tab \(index + 1)'s page is visible to itself when selected (\(ms) ms)")
                let expected = index == 0 ? "Parity" : "Two"
                let text = await eval(views[index], "document.querySelector('h1')?.innerText") as? String
                check(text == expected, "the selected tab has its own document", text ?? "no heading")
                check(await showsColor(colors[index], in: window), "the window displays tab \(index + 1)'s pixels")
                for other in views.indices where other != index {
                    let state = await eval(views[other], "document.visibilityState", timeout: 2) as? String
                    check(state != "visible", "tabs: tab \(other + 1)'s page is hidden while tab \(index + 1) shows", state ?? "no answer (frozen?)")
                }
            }
            // The engine can hide the child independently of the wrapper, even at the same size.
            views[2].page.view?.isHidden = true
            views[2].activateInEngine()
            check(shows(views[2]), "activation uncovers a hidden native page without a resize")
            for i in 0..<12 { window.model.select(tabs[i % 3]) }
            let last = views[2]
            check(await until(3) { self.shows(last) && !window.webContainer.isCovered }, "rapid switches leave the selected tab uncovered")
            check(await showsColor(colors[2], in: window), "the last tab paints after rapid switches")
            // The first tab is the one the engine opened its tabs window with (its "active" tab).
            window.model.select(tabs[1])
            window.model.close(tabs[0])
            await sleep(0.5)
            check(shows(views[1]), "tabs: closing another tab keeps the selected one on screen")
            window.model.select(tabs[2])
            _ = await until(3) { self.shows(views[2]) }
            check(shows(views[2]), "tabs: the next tab still shows")
            let answer = await eval(views[2], "1 + 1") as? NSNumber
            check(answer?.intValue == 2, "tabs: the page still answers")
            window.model.close(tabs[1])
            window.model.close(tabs[2])
        }

        /// Newly opened tabs, each selected once more: with Chromium's remote layers about one in ten stayed white
        /// (`RemoteCoreAnimationAPI` in ChromiumBoot.disabledFeatures).
        func freshTabs(_ window: BrowserWindowController) async {
            let colors = [ArcRGB(0.8, 0.4, 0.2), ArcRGB(0.2, 0.6, 0.4), ArcRGB(0.2, 0.4, 0.8)]
            var blank = 0, checks = 0
            for round in 0..<8 {
                var tabs: [Tab] = []
                defer { for tab in tabs { window.model.close(tab) } }
                for (index, c) in colors.enumerated() {
                    let url = page("p2.html?fresh\(round)\(index)")
                    let tab = window.model.newTab(url: url, select: true)
                    tabs.append(tab)
                    guard let view = await loaded(tab, url) else { check(false, "fresh tab loads"); return }
                    _ = await eval(view, "document.documentElement.style.background = 'rgb(\(c.r*255),\(c.g*255),\(c.b*255))'")
                }
                for (index, tab) in tabs.enumerated() {
                    window.model.select(tab)
                    checks += 1
                    if await !showsColor(colors[index], in: window) { blank += 1 }
                }
            }
            check(blank == 0, "no newly opened tab stays blank when selected", "\(blank) of \(checks)")
        }

        /// A tab can answer JavaScript and produce a Chromium snapshot while the actual window is blank.
        func showsColor(_ color: ArcRGB, in window: BrowserWindowController) async -> Bool {
            await untilAsync(2) {
                guard let browser = window.window, !window.webContainer.isCovered,
                      let shot = ArcGlassSelfTest.Frame.capture(browser) else { return false }
                return shot[shot.width / 2, shot.height / 2].near(color, 0.03)
            }
        }

        /// A wide, bright center must not tint the page margins. Use the same image reader as the sidebar.
        func pageEdges(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            defer { window.model.close(tab) }
            guard let view = await loaded(tab, url) else { check(false, "edge test page loads"); return }
            _ = await eval(view, """
                document.documentElement.style.background = 'linear-gradient(black 25%, #09194b 25% 75%, black 75%)';
                document.body.style = 'margin:0 80px;height:200vh;background:white';
                document.body.textContent = ''; true
                """)
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x: 0, y: 0, width: 16, height: view.bounds.height)
            config.snapshotWidth = 8
            let correct = await untilAsync(3) {
                guard let image = try? await view.takeSnapshot(configuration: config), image.size.width == 8,
                      let rows = ArcPageInk.rows(of: image), let top = rows.first, let bottom = rows.last else { return false }
                return top.near(ArcRGB(gray: 0)) && bottom.near(ArcRGB(9/255, 25/255, 75/255))
            }
            check(correct, "the top and bottom take the edge colors despite a white center")
            guard let chrome = window.chrome as? ArcChrome, chrome.pageInk.isActive, let browser = window.window else { return }
            func margins(_ top: ArcRGB, _ bottom: ArcRGB) async -> Bool {
                await untilAsync(3) {
                    guard let shot = ArcGlassSelfTest.Frame.capture(browser) else { return false }
                    let x = shot.width * 2 / 3, y = Int(3 * shot.scale)
                    return shot[x, y].near(top, 0.03) && shot[x, shot.height - y].near(bottom, 0.03)
                }
            }
            let black = ArcRGB(gray: 0), blue = ArcRGB(9/255, 25/255, 75/255)
            check(await margins(black, blue), "the window margins display the page's two different colors")
            _ = await eval(view, "scrollTo(0, innerHeight); true")
            check(await margins(blue, black), "the window margins follow the page when scrolled")
        }

        /// A page's window.open and target=_blank link become Kite tabs next to it, with their page.
        func popups(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "popups: page"); return }
            let before = window.model.allTabs.count
            _ = await eval(view, "window.open('p2.html?popup', '_blank') ? 1 : 0")
            let opened = await until(5) { window.model.allTabs.count == before + 1 }
            check(opened, "popups: window.open opens a tab", "\(window.model.allTabs.count - before)")
            if opened, let child = window.model.allTabs.first(where: { $0.url?.query == "popup" || ($0.webView?.url?.query == "popup") }) {
                let childView = child.webView as? ChromiumWebView
                let loadedChild = await until(10) { childView?.url?.query == "popup" && childView?.isLoading == false }
                check(loadedChild, "popups: the new tab loads its page", childView?.url?.absoluteString ?? "nil")
                if window.model.selectedTab === child, let childView {
                    _ = await until(3) { self.shows(childView) }
                    check(shows(childView), "popups: the new tab shows")
                }
                window.model.close(child)
            }
            window.model.select(tab)
            let count = window.model.allTabs.count
            _ = await eval(view, "document.getElementById('blank').click(), 1")
            let linked = await until(5) { window.model.allTabs.count == count + 1 }
            check(linked, "popups: a target=_blank link opens a tab")
            for other in window.model.allTabs where other !== tab && other.url?.path == "/p2.html" { window.model.close(other) }
            window.model.close(tab)
        }

        // MARK: Dialogs and choosers

        /// alert/confirm/prompt: WebKit tabs show Kite's sheet on the window. A Chromium page must not hang on one
        /// nobody can see.
        func dialogs(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url), let browser = window.window else { check(false, "dialogs: page"); return }
            _ = await until(3) { self.shows(view) }
            for (kind, script, key, expected) in [
                ("confirm", "window.__answer = confirm('Parity?')", "\r", "true"),
                ("alert", "window.__answer = String(alert('Parity!'))", "\r", "undefined"),
                ("prompt", "window.__answer = prompt('Name?', 'kite')", "\r", "kite"),
                ("confirm cancelled", "window.__answer = confirm('Parity?')", "\u{1b}", "false"),
            ] {
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                _ = await eval(view, "window.__answer = 'pending'; setTimeout(() => { \(script); }, 10), 1")
                var dialog: NSWindow?
                _ = await until(3) {
                    dialog = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && $0.frame.width > 100 }
                    return dialog != nil
                }
                let page = browser.convertToScreen(view.convert(view.bounds, to: nil))
                check(dialog != nil, "dialogs: \(kind) shows a dialog",
                      NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) }.map { "\(type(of: $0)) visible \($0.isVisible) \($0.frame) parent \(String(describing: $0.parent.map { type(of: $0) }))" }.joined(separator: "; "))
                if let dialog {
                    // It belongs to the engine window that sits over the page (frames: TestWindowGuard keeps every engine
                    // widget of a test run off the displays and transparent, so only the windows' relations count here).
                    let engine = dialog.parent
                    check(engine != nil && engine?.parent === browser, "dialogs: \(kind)'s dialog sits over the Kite window",
                          "parent \(String(describing: engine.map { type(of: $0) })) its parent \(String(describing: engine?.parent.map { type(of: $0) }))")
                    _ = page
                    if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: dialog.windowNumber, context: nil, characters: key,
                                                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "\r" ? 36 : 53) {
                        dialog.makeKey()
                        dialog.sendEvent(event)
                        if let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: dialog.windowNumber, context: nil, characters: key,
                                                     charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "\r" ? 36 : 53) {
                            dialog.sendEvent(up)
                        }
                    }
                }
                var answer: String?
                _ = await untilAsync(5) {
                    answer = await self.eval(view, "String(window.__answer)", timeout: 1) as? String
                    return answer != nil && answer != "pending"
                }
                check(answer == expected, "dialogs: \(kind) answers the page", answer ?? "no answer (page blocked)")
                if answer == nil || answer == "pending" {
                    for w in NSApp.windows where !before.contains(ObjectIdentifier(w)) { w.close() }
                    break
                }
            }
            window.model.close(tab)
        }

        /// `<input type=file>`: WebKit tabs show Kite's open panel. A Chromium page asks Kite (`tab:answerFileChooser:`).
        func fileChooser(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "file chooser: page"); return }
            _ = await until(3) { self.shows(view) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("kite-parity-\(UUID().uuidString).txt")
            try? "parity".write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            var asked = false
            let saved = view.onFileChooser
            view.onFileChooser = { _ in asked = true; return [file.path] }
            defer { view.onFileChooser = saved }
            _ = await eval(view, "document.getElementById('file').click(), 1")
            let answered = await until(3) { asked }
            check(answered, "file chooser: the page's chooser reaches Kite")
            let chosen = await untilAsync(3) { (await self.eval(view, "document.getElementById('out').textContent", timeout: 1) as? String)?.contains("kite-parity") == true }
            check(chosen, "file chooser: the chosen file reaches the page")
            window.model.close(tab)
        }

        // MARK: Fullscreen

        /// Send F through AppKit, including the handoff from the previous tab's responder.
        func fullscreenKey(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            defer { window.model.close(tab) }
            guard let view = await loaded(tab, url), let browser = window.window else { check(false, "F test page loads"); return }
            let hasClip = LaunchArguments.bool("KiteChromiumParityVideo")
            let clip = hasClip ? "src=\"movie.mp4\" muted autoplay loop" : ""
            _ = await eval(view, """
                document.body.innerHTML = '<video id="plain" width="420" height="250" controls \(clip)></video><input id="edit">';
                true
                """)
            let other = window.model.newTab(url: page("p2.html"), select: true)
            _ = await loaded(other, page("p2.html"))
            window.model.select(tab)
            _ = await until(2) { self.shows(view) && !window.webContainer.isCovered }
            window.model.close(other)
            func pressF() async {
                guard let target = view.window else { return }
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                                                       context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)
                    else { return }
                    target.sendEvent(event)
                }
                await sleep(0.15)
            }
            func toggle(_ id: String, _ description: String, inFrame: Bool = false) async {
                await pressF()
                let entered = await untilAsync(2) {
                    guard view.window is FullscreenWindow else { return false }
                    guard await self.eval(view, "document.fullscreenElement?.id") as? String == id else { return false }
                    guard inFrame else { return true }
                    guard let tabId = view.page.tabId, let frame = await ChromiumBridge.shared.subframes(tab: tabId).first else { return false }
                    return (try? await ChromiumBridge.shared.executeIsolated(tab: tabId, frame: frame.id,
                              body: "return document.fullscreenElement?.id", arguments: [:])) as? String == "child"
                }
                check(entered, description)
                guard entered else { PageFullscreen.shared.exit(in: view.window); return }
                if hasClip, id == "plain" {
                    let playing = await untilAsync(3) {
                        guard let full = view.window as? FullscreenWindow,
                              await self.eval(view, "document.fullscreenElement?.currentTime > 0.1") as? Bool == true,
                              let shot = ArcGlassSelfTest.Frame.capture(full) else { return false }
                        return shot[shot.width / 2, shot.height / 2].near(ArcRGB(0.2, 0.6, 0.4), 0.06)
                    }
                    check(playing, "the fullscreen window displays the playing H.264 video")
                }
                await pressF()
                let left = await untilAsync(2) {
                    guard view.window === browser else { return false }
                    return await self.eval(view, "!document.fullscreenElement") as? Bool == true
                }
                check(left, "a second F leaves fullscreen for \(id)")
                if !left { PageFullscreen.shared.exit(in: view.window) }
            }
            if hasClip { _ = await eval(view, "document.getElementById('plain').play()") }
            await toggle("plain", "F makes a plain video fullscreen after a tab switch")
            _ = await eval(view, "document.getElementById('edit').focus()")
            await pressF()
            let value = await eval(view, "document.getElementById('edit').value") as? String
            check(view.window === browser && value == "f", "F types into a focused input", value ?? "nil")
            _ = await eval(view, "document.activeElement.blur(); addEventListener('keydown', e => e.preventDefault(), { once:true })")
            await pressF()
            check(view.window === browser, "a site that handles F gets the key to itself")
            _ = await eval(view, """
                document.body.innerHTML = '<div id="player" style="width:420px"><video width="420" height="250"></video><button>Play</button></div>'; true
                """)
            await toggle("player", "F keeps a custom player's controls on screen")
            let key = PageFullscreen.fKeyDefault, old = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.set(false, forKey: key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            await sleep(0.2)
            await pressF()
            check(view.window === browser, "disabling F affects the open document")
            // A cross-site frame created after the setting changed has its own isolated world.
            _ = await eval(view, """
                const player = document.createElement('iframe');
                player.src = 'http://localhost:' + location.port + '/frame.html';
                player.id = 'embed'; player.width = 420; player.height = 250; player.allowFullscreen = true;
                document.body.appendChild(player); true
                """)
            let disabled = await untilAsync(3) {
                guard let id = view.page.tabId, let frame = await ChromiumBridge.shared.subframes(tab: id).first else { return false }
                return (try? await ChromiumBridge.shared.executeIsolated(tab: id, frame: frame.id,
                          body: "return window.__kiteVideoFEnabled", arguments: [:])) as? Bool == false
            }
            check(disabled, "a new embedded player inherits the current shortcut preference")
            UserDefaults.standard.set(old, forKey: key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            await sleep(0.2)
            await toggle("player", "enabling F affects the open document")
            _ = await eval(view, "document.getElementById('player').remove(); true")
            await toggle("embed", "F makes an unfocused embedded player fullscreen")
            _ = await eval(view, "document.getElementById('embed').focus(); true")
            await toggle("embed", "F reaches a focused cross-site player", inFrame: true)
        }

        /// A page fills Kite's fullscreen window and returns to its original position.
        func fullscreen(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url), let browser = window.window else { check(false, "fullscreen: page"); return }
            _ = await until(3) { self.shows(view) }
            let parent = view.superview
            let frame = view.frame
            let result = await eval(view, "document.getElementById('fs').requestFullscreen().then(() => 'ok', e => 'error ' + e.name + ': ' + e.message)") as? String
            check(result == "ok", "fullscreen: the page's request is granted", result ?? "no reply")
            let entered = await until(3) { PageFullscreen.shared.isActive(in: view) }
            check(entered, "fullscreen: Kite presents the page in fullscreen")
            check(!browser.styleMask.contains(.fullScreen), "fullscreen: the Kite window itself doesn't go full screen")
            // The engine asks for the keyboard for its invisible window here; keys must stay with the page's window.
            let engineWindows = ChromiumRuntime.shared.engineNSWindows.filter { $0.parent != nil }
            check(!engineWindows.isEmpty && engineWindows.allSatisfy { !$0.canBecomeKey && !$0.canBecomeMain },
                  "fullscreen: the engine's invisible window can't take the keyboard", "\(engineWindows.map(\.canBecomeKey))")
            check(view.window is FullscreenWindow, "fullscreen: the page is in Kite's fullscreen window",
                  String(describing: view.window.map { type(of: $0) }))
            if let screen = view.window?.screen ?? NSScreen.main {
                let size = view.frame.size
                check(size.width >= screen.frame.width * 0.9 && size.height >= screen.frame.height * 0.85,
                      "fullscreen: the page fills the screen", "\(size) on \(screen.frame.size)")
            }
            let element = await eval(view, "document.fullscreenElement?.id") as? String
            check(element == "fs", "fullscreen: the page's element is the fullscreen element", element ?? "nil")
            // Esc, as the fullscreen window takes it.
            if let fullscreenWindow = view.window as? FullscreenWindow,
               let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: fullscreenWindow.windowNumber, context: nil, characters: "\u{1b}",
                                          charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                fullscreenWindow.sendEvent(esc)
            } else {
                _ = PageFullscreen.shared.exit(in: view.window)
            }
            let left = await until(3) { !PageFullscreen.shared.isActive(in: view) && view.window === browser }
            check(left, "fullscreen: Esc leaves it")
            check(view.superview === parent && view.frame == frame, "fullscreen: the page is back where it was",
                  "\(String(describing: view.superview.map { type(of: $0) })) \(view.frame) vs \(frame)")
            let exited = await untilAsync(2) { await self.eval(view, "!document.fullscreenElement") as? Bool == true }
            check(exited, "fullscreen: the page left fullscreen too")
            // The page leaving by itself (a player's exit button): the engine reports it.
            _ = await eval(view, "document.getElementById('fs').requestFullscreen().then(() => 'ok', e => 'error')")
            check(await until(3) { PageFullscreen.shared.isActive(in: view) }, "fullscreen: the page can enter again")
            _ = await eval(view, "document.exitFullscreen().then(() => 'ok', e => 'error')")
            let restored = await until(3) { !PageFullscreen.shared.isActive(in: view) && view.window === browser }
            check(restored, "fullscreen: the page's own exit brings it back")
            check(shows(view), "fullscreen: the page shows in the tab again")
            window.model.close(tab)
        }

        // MARK: Find, zoom

        func findAndZoom(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "find: page"); return }
            _ = await until(3) { self.shows(view) }
            window.showFindBar(nil)
            window.find("needle", backwards: false)
            let found = await until(3) { window.webContainer.findBar.matchDescription.contains("3") }
            check(found, "find: ⌘F finds the page's matches", "'\(window.webContainer.findBar.matchDescription)'")
            window.find("needle", backwards: false)
            let second = await until(3) { window.webContainer.findBar.matchDescription.hasPrefix("2") }
            check(second, "find: Next goes to the next match", "'\(window.webContainer.findBar.matchDescription)'")
            window.find("absent-word", backwards: false)
            let none = await until(3) { window.webContainer.findBar.matchDescription == "No results" }
            check(none, "find: no matches says so", "'\(window.webContainer.findBar.matchDescription)'")
            window.webContainer.findBar.onClose?()

            let ratio = await eval(view, "window.devicePixelRatio") as? NSNumber
            window.zoomIn(nil)
            let zoomed = await until(3) { abs(view.pageZoom - 1.1) < 0.01 }
            let after = await eval(view, "window.devicePixelRatio") as? NSNumber
            check(zoomed && (after?.doubleValue ?? 0) > (ratio?.doubleValue ?? 0), "zoom: ⌘+ zooms the page",
                  "zoom \(view.pageZoom) dpr \(String(describing: ratio)) → \(String(describing: after))")
            window.actualSize(nil)
            _ = await until(3) { abs(view.pageZoom - 1) < 0.01 }
            check(abs(view.pageZoom - 1) < 0.01, "zoom: ⌘0 goes back")
            window.model.close(tab)
        }

        // MARK: Title, favicon

        func titleAndFavicon(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "title: page"); return }
            _ = await eval(view, "document.title = 'Changed title', 1")
            let titled = await until(3) { tab.title == "Changed title" }
            check(titled, "title: a page's new title reaches the tab", tab.title)
            let icon = await until(8) { tab.favicon != nil }
            check(icon, "favicon: the page's icon reaches the tab")
            window.model.close(tab)
        }

        // MARK: Reader mode, Kite's own pages

        /// The article's CSP refuses inline styles and its script keeps running, as on many news sites.
        func readerMode(_ window: BrowserWindowController) async {
            let start = page("p2.html"), url = page("article.html")
            let tab = window.model.newTab(url: start, select: true)
            defer { window.model.close(tab) }
            guard await loaded(tab, start) != nil else { check(false, "reader: first page"); return }
            tab.load(url)
            guard let view = await loaded(tab, url) else { check(false, "reader: article"); return }
            func shown() async -> Bool { await eval(view, "!!document.querySelector('.kr-page')") as? Bool == true }
            func enter() async -> Bool {
                guard await until(4, { ReaderMode.isAvailable(tab) && !ReaderMode.isActive(tab) }) else { return false }
                ReaderMode.toggle(tab)
                return await untilAsync(4) { ReaderMode.isActive(tab) ? await shown() : false }
            }
            check(await enter(), "reader: opens on an article")
            check(tab.url == url && view.url == url, "reader: the tab keeps the article's address", tab.url?.absoluteString ?? "nil")
            let style = await eval(view, "getComputedStyle(document.querySelector('.kr-bar')).position") as? String
            check(style == "sticky", "reader: its styles apply despite the site's CSP", style ?? "nil")
            _ = await eval(view, "document.querySelector('.kr-bar [data-theme=sepia]').click()")
            let sepia = await untilAsync(2) { await self.eval(view, "getComputedStyle(document.documentElement).backgroundColor") as? String == "rgb(244, 236, 216)" }
            check(sepia, "reader: the theme buttons work")
            UserDefaults.standard.removeObject(forKey: "readerTheme")
            await sleep(0.4)
            check(await eval(view, "document.querySelectorAll('.site-ad').length") as? Int == 0, "reader: the site's scripts add nothing to it")
            _ = await eval(view, "document.querySelector('.kr-exit').click()")
            func article() async -> Bool {
                await untilAsync(5) { !ReaderMode.isActive(tab) && !view.isLoading && view.url == url
                    ? await self.eval(view, "!!document.querySelector('#story')") as? Bool == true : false }
            }
            check(await article(), "reader: Exit brings the article back")
            check(await enter(), "reader: opens again")
            tab.goBack()
            check(await article(), "reader: Back returns to the article")
            tab.goBack()
            check(await until(5) { view.url == start }, "reader: the next Back goes to the page before it", view.url?.absoluteString ?? "nil")
        }

        /// The page Kite shows after repeated crashes stands for the address and reloads it.
        func crashedPage(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            defer { window.model.close(tab) }
            guard let view = await loaded(tab, url) else { check(false, "crashed page: page"); return }
            func showsCrash() async -> Bool {
                await untilAsync(5) { view.isLoading ? false : await self.eval(view, "document.querySelector('h1')?.innerText") as? String == "This page crashed" }
            }
            func recovers() async -> Bool {
                await untilAsync(5) { view.isLoading ? false : await self.eval(view, "document.querySelector('h1')?.innerText") as? String == "Parity" }
            }
            ErrorPage.showCrashed(url: url, in: view)
            check(await showsCrash() && tab.url == url, "crashed page: keeps the page's address", tab.url?.absoluteString.prefix(80).description ?? "nil")
            check(!view.navigationEntries.contains { $0.url.scheme == "data" }, "crashed page: history has the address too")
            _ = await eval(view, "document.querySelector('button').click()")
            check(await recovers(), "crashed page: its Reload button loads the page")
            ErrorPage.showCrashed(url: url, in: view)
            _ = await showsCrash()
            tab.reload()
            check(await recovers(), "crashed page: ⌘R loads the page")
        }

        // MARK: Print

        func printing(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url), let browser = window.window else { check(false, "print: page"); return }
            var job: NSPrintOperation?
            var finished = false
            SavePage.printPanelForTesting = { operation, done in job = operation; done() }
            defer { SavePage.printPanelForTesting = nil }
            SavePage.printWithPanel(view, in: browser) { finished = true }
            _ = await until(10) { finished }
            check(job != nil && job?.view != nil && job?.view !== view, "print: ⌘P prints the Chromium page (not the empty WebKit view)",
                  "job \(job != nil) view \(String(describing: job?.view.map { type(of: $0) }))")
            window.model.close(tab)
        }

        // MARK: Context menus, permissions, print, developer tools

        /// A right click: Chromium's menu (its own items, Open Link in New Tab …) with Kite's page items.
        func contextMenus(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "menu: page"); return }
            _ = await until(3) { self.shows(view) }
            func rightClick(_ x: Int, _ y: Int, pick: String? = nil) async -> [String] {
                ChromiumWebView.lastContextMenu = []
                ChromiumWebView.menuPick = pick
                for type in ["mousePressed", "mouseReleased"] {
                    _ = try? await view.devTools("Input.dispatchMouseEvent", ["type": type, "x": x, "y": y, "button": "right", "clickCount": 1], timeout: 3)
                }
                _ = await until(3) { !ChromiumWebView.lastContextMenu.isEmpty }
                return ChromiumWebView.lastContextMenu
            }
            func browserWindows() -> [BrowserWindowController] {
                NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }
            }
            func linkTabs() -> [Tab] {
                browserWindows().flatMap { $0.model.allTabs }.filter {
                    $0.url?.query == "blank" || ($0.webView?.url?.query == "blank")
                }
            }
            let link = await eval(view, "(() => { const r = document.getElementById('blank').getBoundingClientRect(); return [Math.round(r.x + 5), Math.round(r.y + r.height / 2)]; })()") as? [NSNumber]
            if let link, link.count == 2 {
                let (x, y) = (link[0].intValue, link[1].intValue)
                let items = await rightClick(x, y)
                note("menu: link \(items.filter { !$0.isEmpty })")
                check(items.contains("Open Link in New Tab"), "menu: a link's menu opens it in a new tab")
                check(items.contains { $0.hasPrefix("Copy Link") }, "menu: a link's menu copies it")
                // Chromium's own items land in Kite, not in the hidden engine window. (Open Link in Incognito Window
                // opens a window of the engine's own: see docs/chromium-engine.md, not tested here.)
                for (label, wantsPrivate) in [("Open Link in New Tab", false), ("Open Link in New Window", false)] {
                    let windowsBefore = Set(browserWindows().map(ObjectIdentifier.init))
                    _ = await rightClick(x, y, pick: label)
                    let landed = await until(5) { !linkTabs().isEmpty }
                    let tabs = linkTabs()
                    let newWindow = browserWindows().contains { !windowsBefore.contains(ObjectIdentifier($0)) }
                    check(landed && tabs.allSatisfy { $0.isPrivate == wantsPrivate }, "menu: \(label) opens a Kite tab",
                          "tabs \(tabs.count) private \(tabs.map(\.isPrivate)) new window \(newWindow)")
                    for other in tabs { other.owner?.close(other) }
                    for controller in browserWindows() where !windowsBefore.contains(ObjectIdentifier(controller)) { controller.window?.close() }
                    _ = await until(2) { linkTabs().isEmpty }
                    window.model.select(tab)
                    _ = await until(3) { self.shows(view) }
                }
            }
            let items = await rightClick(600, 500)
            note("menu: page \(items.filter { !$0.isEmpty })")
            check(items.contains("Add Page to Reading List"), "menu: the page menu has Kite's items")
            check(items.contains { $0.localizedCaseInsensitiveContains("Reload") }, "menu: the page menu reloads")
            window.model.close(tab)
        }

        /// A site asking for a permission gets Kite's sheet on the window.
        func permissions(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url), let browser = window.window else { check(false, "permissions: page"); return }
            _ = await until(3) { self.shows(view) }
            _ = await eval(view, "Notification.requestPermission().then(p => window.__permission = p), 1")
            let sheet = await until(4) { browser.attachedSheet != nil }
            check(sheet, "permissions: a site's request asks on the window")
            if let alert = browser.attachedSheet {
                // "Don't Allow"
                let buttons = (alert.contentView?.subviews ?? []).flatMap { [$0] + $0.subviews }.compactMap { $0 as? NSButton }
                buttons.first { $0.title == "Don't Allow" }?.performClick(nil)
            }
            let answered = await untilAsync(4) { (await self.eval(view, "String(window.__permission)", timeout: 1) as? String) == "denied" }
            check(answered, "permissions: the answer reaches the page")
            // The print command is tested with an intercepted panel above. Probing
            // window.print() opens a native preview that can activate the test app.
            if let sheet = browser.attachedSheet { browser.endSheet(sheet) }
            window.model.close(tab)
        }

        /// ⌥⌘I: Chromium's developer tools in a window of their own; again closes them.
        func developerTools(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "devtools: page"); return }
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            DevTools.toggleInspector(view)
            await sleep(2)
            note("devtools: view \(view.page.devToolsView != nil) new windows \(NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) }.map { "\(type(of: $0)) “\($0.title)” visible \($0.isVisible) \($0.frame.size)" })")
            let open = await until(5) { DevTools.isInspectorOpen(view) && NSApp.windows.contains { $0.title.hasPrefix("Developer Tools") && $0.isVisible } }
            check(open, "devtools: ⌥⌘I opens Chromium's developer tools in a window")
            DevTools.toggleInspector(view)
            let closed = await until(5) { !DevTools.isInspectorOpen(view) && !NSApp.windows.contains { $0.title.hasPrefix("Developer Tools") && $0.isVisible } }
            check(closed, "devtools: ⌥⌘I again closes them")
            window.model.close(tab)
        }

        // MARK: Crashes, sleep, engine switches

        /// A renderer that goes away (crash, the system taking memory back): the tab comes back with its page, as a
        /// WebKit tab does after its web content process ended.
        func rendererGone(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url) else { check(false, "crash: page"); return }
            _ = await until(3) { self.shows(view) }
            _ = try? await view.devTools("Page.crash", [:], timeout: 2)
            await sleep(1.5)
            let back = await until(10) {
                (tab.webView as? ChromiumWebView).map { !$0.isLoading && $0.url == url } ?? false
            }
            let current = tab.webView as? ChromiumWebView
            let answers = current != nil ? (await eval(current!, "1 + 1", timeout: 3) as? NSNumber)?.intValue == 2 : false
            check(back && answers, "crash: the selected tab reloads its page", "back \(back) answers \(answers)")
            if let current { check(shows(current), "crash: and shows it") }
            window.model.close(tab)
        }

        /// A Chromium tab's hover card shows the memory of the processes drawing it, and its engine.
        func hoverCard(_ window: BrowserWindowController) async {
            let url = page("p.html")
            let tab = window.model.newTab(url: url, select: true)
            guard let view = await loaded(tab, url), let id = view.page.tabId else { check(false, "hover card: page"); return }
            let pids = await ChromiumProcesses.current()[id] ?? []
            let empty = TaskManager.webProcessID(view)
            check(!pids.isEmpty && !pids.contains { $0 == empty }, "hover card: the engine names the tab's process", "\(pids), WebKit's \(String(describing: empty))")
            let card = HoverCard.shared
            _ = card.layoutForTesting(tab, appearance: nil)
            let shown = await until(3) { card.memoryLine.hasSuffix("MB") }
            check(shown && card.engineLine == "Chromium", "hover card: a Chromium tab's memory and engine", "\"\(card.memoryLine)\" \"\(card.engineLine)\"")
            card.hide()
            window.model.close(tab)
        }

        /// A sleeping tab wakes with its page in place.
        func sleeping(_ window: BrowserWindowController) async {
            let url = page("p.html"), other = page("p2.html")
            let tab = window.model.newTab(url: url, select: true)
            guard await loaded(tab, url) != nil else { check(false, "sleep: page"); return }
            let otherTab = window.model.newTab(url: other, select: true)
            _ = await loaded(otherTab, other)
            tab.discard()
            check(tab.webView == nil, "sleep: the tab sleeps")
            window.model.select(tab)
            let woken = await loaded(tab, url)
            check(woken != nil, "sleep: selecting it wakes it on its page", tab.webView?.url?.absoluteString ?? "nil")
            if let woken {
                _ = await until(3) { self.shows(woken) }
                check(shows(woken), "sleep: the woken page shows")
            }
            window.model.close(otherTab)
            window.model.close(tab)
        }

        /// A tab that went to WebKit (a site rule) and then to a third site on Chromium loads that site, not the page
        /// it had before it left Chromium.
        func engineSwitchTarget(_ window: BrowserWindowController) async {
            guard let port = base.port else { return }
            let saved = EngineMode.siteRules
            EngineMode.siteRules = ["localhost": .webkit]
            defer { EngineMode.siteRules = saved }
            let first = page("p.html"), webkit = URL(string: "http://localhost:\(port)/p2.html")!, third = page("p2.html?third")
            let tab = window.model.newTab(url: first, select: true)
            _ = await loaded(tab, first)
            tab.load(webkit)
            _ = await until(15) { !(tab.webView is ChromiumWebView) && tab.webView?.url == webkit && tab.webView?.isLoading == false }
            tab.load(third)
            let arrived = await until(15) { (tab.webView as? ChromiumWebView)?.url == third && tab.webView?.isLoading == false }
            check(arrived, "switching: back on Chromium the tab loads the new site", tab.webView?.url?.absoluteString ?? "nil")
            window.model.close(tab)
        }
    }
}
#endif
