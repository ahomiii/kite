#if DEBUG
import AppKit
import WebKit

/// Debug-only check that keystrokes and clicks reach the page with no extra click
/// whenever Kite comes to the front (KeyboardFocus, first mouse), in both layouts.
///
/// Kite never activates in background test mode, so activation is simulated the way
/// AppKit delivers it: `KiteApplication.testKeyWindow` stands in for the key window
/// (WebKit reads it through `NSApp.keyWindow`), the window, app and workspace
/// notifications are posted as AppKit and the Dock post them (Space switch, ⌘Tab, the
/// Dock, deminiaturize, wake, display change), and `KeyboardFocus`'s seams stand in for
/// `NSApp.isActive`, `makeKey` and the active Space. Keystrokes are real NSEvents through
/// `NSApp.sendEvent`; clicks are real NSEvents through `NSWindow.sendEvent` to a window
/// that is not key (AppKit's first-mouse path). Pages check what a site sees: their own
/// key handlers (a YouTube-like Space toggle), a Docs-like editor in an iframe receiving
/// typed text, `document.hasFocus()`, focus/blur events.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteFocusSelfTest YES
/// Prints "FOCUS SELFTEST: n passed, m failed" and quits.
@MainActor
enum FocusSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteFocusSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print("FOCUS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor final class Runner {
        let app: AppDelegate
        var server: SelfTestHTTPServer!
        var base = ""
        var passed = 0, failed = 0
        var preset: Interface = .brave
        var controller: BrowserWindowController!
        var model: BrowserModel { controller.model }
        var window: NSWindow { controller.window! }
        var kite: KiteApplication { NSApp as! KiteApplication }
        var label = ""

        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String) {
            let text = "[\(preset.rawValue)\(label.isEmpty ? "" : " " + label)] \(name)"
            if ok { passed += 1; print("  ok   \(text)") } else { failed += 1; print("  FAIL \(text)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if condition() { return true }
                await sleep(0.02)
            }
            return condition()
        }

        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
            catch { return "error: \(error.localizedDescription)" }
        }

        func url(_ path: String) -> URL { URL(string: base + path)! }

        // MARK: Pages

        /// YouTube-like: Space toggles playback through the page's own handler (not in an
        /// input); focus/blur and clicks are logged.
        nonisolated static let videoPage = """
        <!doctype html><html><head><meta charset=utf-8><title>video</title></head>
        <body style="margin:0;height:3000px;font:16px -apple-system">
        <div id=player style="position:fixed;inset:0;background:#123"><video id=v muted playsinline style="width:100%;height:100%"></video></div>
        <input id=search style="position:fixed;top:4px;left:4px;width:80px">
        <script>
        window.log = []; window.spaces = 0; window.playing = false; window.typed = '';
        addEventListener('focus', () => log.push('focus')); addEventListener('blur', () => log.push('blur'));
        document.addEventListener('keydown', e => {
          if (e.code === 'Space' && !(e.target.isContentEditable || /INPUT|TEXTAREA/.test(e.target.tagName))) {
            e.preventDefault(); spaces++; playing = !playing;
            const v = document.getElementById('v'); (playing ? v.play() : Promise.resolve(v.pause())).catch(() => {});
          } else if (e.key.length === 1) { typed += e.key; }
        });
        window.clicks = []; for (const t of ['mousedown', 'mouseup', 'click']) addEventListener(t, e => clicks.push(t + '@' + (e.target.id || e.target.localName)), true);
        </script></body></html>
        """

        /// Google Docs-like: the text goes to a contenteditable in an iframe, focused at load.
        nonisolated static let docsPage = """
        <!doctype html><html><head><meta charset=utf-8><title>docs</title></head><body style="margin:0">
        <script>window.log = [];</script>
        <iframe id=f style="width:100%;height:400px;border:0" srcdoc="<body style='margin:0'><div id=ed contenteditable style='min-height:300px;font:16px serif'></div><script>addEventListener('focus', () => parent.log.push('focus')); addEventListener('blur', () => parent.log.push('blur')); ed.focus();</script></body>"></iframe>
        </body></html>
        """

        func startServer() async -> Bool {
            guard let server = try? SelfTestHTTPServer(route: { path in
                var response = SelfTestHTTPServer.Response()
                if path.hasPrefix("/video") { response.body = Data(Self.videoPage.utf8) }
                else if path.hasPrefix("/docs") { response.body = Data(Self.docsPage.utf8) }
                else if path.hasPrefix("/slow") { response.body = Data(Self.videoPage.utf8); response.delay = 1.5 }
                else { response.status = "404 Not Found" }
                return response
            }) else { return false }
            self.server = server
            let port = await server.start()
            base = "http://127.0.0.1:\(port)"
            return port != 0
        }

        @discardableResult
        func open(_ path: String, in controller: BrowserWindowController? = nil, select: Bool = true) async -> Tab {
            let controller = controller ?? self.controller!
            let tab = controller.model.newTab(url: url(path), select: select)
            let webView = tab.makeWebView()
            _ = await until(5) { !tab.isLoading && webView.url?.path == path.split(separator: "?").first.map(String.init) }
            await sleep(0.1)
            return tab
        }

        // MARK: Activation (as AppKit and the Dock deliver it)

        enum Route: String, CaseIterable {
            case spaceSwitch = "Space switch", commandTab = "⌘Tab", dock = "Dock click", missionControl = "Mission Control"
            case deminiaturize = "deminiaturize", wake = "wake from sleep", unlock = "unlock", display = "display change"
            case noKeyWindow = "activation without a key window"
        }

        /// Kite goes to the background (another app, another Space).
        func deactivate(_ host: NSWindow? = nil) {
            let host = host ?? window
            KeyboardFocus.testActive = false
            kite.testKeyWindow = nil
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        }

        /// AppKit makes `host` key (the window server's choice), as the notifications go.
        func becomeKey(_ host: NSWindow) {
            kite.testKeyWindow = host
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: host)
        }

        /// Kite comes back by `route`. `key`: the window AppKit makes key (nil: none).
        func activate(_ route: Route, key: NSWindow?) {
            KeyboardFocus.testActive = true
            let center = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
            switch route {
            case .spaceSwitch, .missionControl:
                if let key { becomeKey(key) }
                center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
            case .commandTab, .dock:
                if let key { becomeKey(key) }
                center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                if route == .dock { _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true) }
            case .deminiaturize:
                center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                if let key { center.post(name: NSWindow.didDeminiaturizeNotification, object: key); becomeKey(key) }
            case .wake, .unlock, .display:
                // The Mac wakes with Kite in front: it never stopped being active, nothing becomes key.
                if let key { kite.testKeyWindow = key }
                let name: Notification.Name = route == .wake ? NSWorkspace.didWakeNotification
                    : route == .unlock ? NSWorkspace.sessionDidBecomeActiveNotification : NSApplication.didChangeScreenParametersNotification
                if route == .display { center.post(name: name, object: NSApp) } else { workspace.post(name: name, object: NSWorkspace.shared) }
                if route == .wake { workspace.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared) }
            case .noKeyWindow:
                kite.testKeyWindow = nil
                center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
            }
        }

        // MARK: Keys

        func key(_ char: String, code: UInt16, in host: NSWindow? = nil) async {
            let number = (host ?? kite.testKeyWindow)?.windowNumber ?? 0
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: number, context: nil, characters: char, charactersIgnoringModifiers: char,
                                                isARepeat: false, keyCode: code) {
                    NSApp.sendEvent(event)
                }
            }
            await sleep(0.05)
        }
        func space() async { await key(" ", code: 49) }

        /// Space reached the page's own handler (once).
        func spaceReaches(_ tab: Tab, _ name: String) async {
            let before = Int(await js(tab.webView, "return spaces")) ?? -1
            await space()
            var now = -1
            for _ in 0..<20 {
                now = Int(await js(tab.webView, "return spaces")) ?? -1
                if now == before + 1 { break }
                await sleep(0.05)
            }
            var detail = ""
            if now != before + 1 {
                detail = await js(tab.webView, "return [document.activeElement && (document.activeElement.id || document.activeElement.localName), document.hasFocus(), String(document.fullscreenElement && document.fullscreenElement.id), JSON.stringify(typed)].join()")
                detail += " responder \(tab.webView?.window.map(responderName) ?? "no window") key \(kite.testKeyWindow === tab.webView?.window)"
            }
            check(now == before + 1, "\(name): Space reaches the page's player (no click) (\(before) → \(now)) \(detail)")
        }

        func responderName(_ host: NSWindow) -> String {
            host.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        }

        func pageFocused(_ tab: Tab, in host: NSWindow? = nil) -> Bool {
            let host = host ?? window
            guard let webView = tab.webView else { return false }
            return host.firstResponder === webView
        }

        /// The page sees the window focused: document.hasFocus(), and a focus event after the blur.
        func pageSeesFocus(_ tab: Tab, _ name: String) async {
            var state = ""
            for _ in 0..<40 {
                state = await js(tab.webView, "return [document.hasFocus(), document.visibilityState, log.slice(-1)[0] || ''].join()")
                if state.hasPrefix("true,visible,focus") { break }
                await sleep(0.05)
            }
            check(state.hasPrefix("true,visible,focus"), "\(name): the page has the focus again (hasFocus, visible, focus event: \(state))")
        }

        // MARK: Run

        func run() async {
            print("Focus self-test")
            guard await startServer() else { check(false, "test server starts"); return }
            Preferences.shared.searchSuggestions = false
            KeyboardFocus.testMakeKey = { [weak self] window in self?.becomeKey(window) }
            defer {
                KeyboardFocus.testActive = nil
                KeyboardFocus.testMakeKey = nil
                KeyboardFocus.testOnActiveSpace = nil
                kite.testKeyWindow = nil
            }
            let only = LaunchArguments.string("KiteFocusPresets")?.split(separator: ",").compactMap { Interface(named: String($0)) }
            for preset in Interface.allCases where only?.contains(preset) ?? true {
                self.preset = preset
                print("- \(preset.title)")
                Preferences.shared.interface = preset
                await sleep(0.3)
                await setUp()
                // -KiteFocusSections docs,split: only those (quicker runs while debugging).
                let sections = LaunchArguments.string("KiteFocusSections")?.split(separator: ",").map(String.init)
                let all: [(String, () async -> Void)] = [
                    ("routes", routes), ("lost focus", lostFocus), ("docs", docs), ("tab click", tabClick),
                    ("tab switch", tabSwitch), ("chrome field", chromeField), ("split", split), ("peek", peek),
                    ("page fullscreen", pageFullscreen), ("fullscreen space", fullscreenSpace), ("windows", windows),
                    ("agent window", agentWindow), ("first mouse", firstMouse),
                ]
                for (name, section) in all where sections?.contains(name.replacingOccurrences(of: " ", with: "")) ?? true {
                    label = name
                    await section()
                }
                label = ""
            }
            check(!NSApp.isActive, "Kite never activated during the test")
            server.stop()
        }

        var video: Tab!
        var docsTab: Tab!

        func setUp() async {
            for controller in app.windows { controller.window?.close() }
            await sleep(0.1)
            controller = app.openWindow(model: BrowserModel(isPrivate: false))
            video = await open("/video")
            docsTab = await open("/docs", select: false)
            for tab in model.allTabs where tab !== video && tab !== docsTab { model.close(tab) }
            model.select(video)
            await sleep(0.1)
            window.makeFirstResponder(video.webView)
            becomeKey(window)
            KeyboardFocus.testActive = true
            await sleep(0.1)
            check(model.allTabs.count == 2 && pageFocused(video), "fixture: video + docs tabs, page focused")
        }

        /// Kite back by every route, the page focused before: keys reach it at once.
        func routes() async {
            for route in Route.allCases {
                model.select(video)
                window.makeFirstResponder(video.webView)
                becomeKey(window)
                await sleep(0.05)
                deactivate()
                _ = await js(video.webView, "return 1")
                activate(route, key: window)
                check(kite.testKeyWindow === window && pageFocused(video), "\(route.rawValue): page is first responder of the key window (\(responderName(window)))")
                await spaceReaches(video, route.rawValue)
                if route == .spaceSwitch || route == .commandTab || route == .noKeyWindow { await pageSeesFocus(video, route.rawValue) }
            }
        }

        /// The window's focus was lost while Kite was away (a page view removed with the
        /// focus, a chrome container): every route gives it back to the page.
        func lostFocus() async {
            for (index, route) in Route.allCases.enumerated() {
                model.select(video)
                window.makeFirstResponder(video.webView)
                becomeKey(window)
                deactivate()
                window.makeFirstResponder(nil)
                // Every other route: a chrome container has it (Arc's root view).
                if index % 2 == 1, let root = controller.chrome.view as NSView?, root.acceptsFirstResponder { window.makeFirstResponder(root) }
                activate(route, key: window)
                check(pageFocused(video), "\(route.rawValue): focus lost while away → back in the page (\(responderName(window)))")
                await spaceReaches(video, route.rawValue)
            }
            // A window ordered in again with no first responder (deminiaturize, unhide, Space
            // moves): AppKit picks a first key view as if Tab was pressed; the page must keep
            // its own focused element (not jump to its first input).
            window.makeFirstResponder(video.webView)
            _ = await js(video.webView, "document.activeElement.blur(); return 1")
            window.orderOut(nil)
            window.makeFirstResponder(nil)
            window.orderBack(nil)
            await sleep(0.1)
            becomeKey(window)
            let element = await js(video.webView, "return document.activeElement && (document.activeElement.id || document.activeElement.localName)")
            check(pageFocused(video) && element == "body", "window ordered in again: page focused, its focus not moved to its first input (\(responderName(window)), \(element))")
            await spaceReaches(video, "window ordered in again")
            // AppKit sets the first responder after its notifications: the next turns repair too.
            becomeKey(window)
            window.makeFirstResponder(nil)
            KeyboardFocus.repairSoon("test")
            window.makeFirstResponder(nil)   // lost again right after (as AppKit may)
            check(await until(1) { pageFocused(video) }, "a focus lost right after activation is repaired on the next turns")
        }

        /// Docs-like editor in an iframe: typing lands in it after coming back.
        func docs() async {
            model.select(docsTab)
            await sleep(0.2)
            becomeKey(window)
            check(pageFocused(docsTab), "selecting the docs tab gives its page the focus (\(responderName(window)))")
            _ = await js(docsTab.webView, "const d = f.contentDocument; d.getElementById('ed').textContent = ''; d.getElementById('ed').focus(); return 1")
            await key("a", code: 0)
            let first = await js(docsTab.webView, "return f.contentDocument.getElementById('ed').textContent")
            check(first == "a", "typing lands in the editor (\(first))")
            for route in [Route.spaceSwitch, .commandTab, .dock, .noKeyWindow] {
                deactivate()
                await sleep(0.1)
                let away = await js(docsTab.webView, "return [document.hasFocus(), f.contentDocument.hasFocus(), log.slice(-1)[0]].join()")
                if route == .spaceSwitch { check(away == "false,false,blur", "away: the page knows it lost the focus (\(away))") }
                if route == .noKeyWindow { window.makeFirstResponder(nil) }
                activate(route, key: route == .noKeyWindow ? nil : window)
                await key("x", code: 7)
                let text = await js(docsTab.webView, "return f.contentDocument.getElementById('ed').textContent")
                let focus = await js(docsTab.webView, """
                  const d = f.contentDocument; return [document.hasFocus(), d.hasFocus(), d.activeElement.id, f.contentWindow.getSelection().rangeCount, log.slice(-1)[0]].join()
                """)
                check(text.hasSuffix("x") && text.filter { $0 == "x" }.count == ([Route.spaceSwitch, .commandTab, .dock, .noKeyWindow].firstIndex(of: route)! + 1),
                      "\(route.rawValue): the first typed key lands in the editor (\(text))")
                check(focus == "true,true,ed,1,focus", "\(route.rawValue): editor focused with its caret, page focused (\(focus))")
            }
            model.select(video)
            await sleep(0.1)
        }

        /// A click on a tab (Brave's strip, Arc's sidebar) leaves the keys in the new page.
        func tabClick() async {
            becomeKey(window)
            window.makeFirstResponder(video.webView)
            guard let point = tabPoint(docsTab) else { check(false, "tab on screen"); return }
            click(at: point)
            _ = await until(2) { model.selectedTab === docsTab }
            await sleep(0.1)
            check(model.selectedTab === docsTab && pageFocused(docsTab), "clicking a tab selects it and keeps the keys in its page (\(responderName(window)))")
            guard let back = tabPoint(video) else { return }
            click(at: back)
            _ = await until(2) { model.selectedTab === video }
            await sleep(0.1)
            check(model.selectedTab === video && pageFocused(video), "clicking back: the page has the keys (\(responderName(window)))")
            await spaceReaches(video, "after a tab click")
            // Then away and back (the owner's case): still the page.
            deactivate()
            activate(.spaceSwitch, key: window)
            await spaceReaches(video, "tab click, then a Space switch")
            // A click on the chrome around the page (Arc's root, the empty strip).
            if let point = chromeBackgroundPoint() {
                click(at: point)
                await sleep(0.05)
                check(pageFocused(video), "a click on the chrome background leaves the keys in the page (\(responderName(window)))")
            }
        }

        /// Switching to a tab whose page hasn't painted yet (restored, slept, loaded in the
        /// background): the outgoing page stays on screen meanwhile, the keys go to the new one.
        func tabSwitch() async {
            becomeKey(window)
            window.makeFirstResponder(video.webView)
            let fresh = model.newTab(url: url("/slow"), select: false)
            await sleep(0.05)
            model.select(fresh)
            await sleep(0.05)
            check(fresh.webView.map { window.firstResponder === $0 } ?? false,
                  "a tab still painting gets the keys at once (\(responderName(window)), covered \(controller.webContainer.isCovered))")
            _ = await until(5) { !fresh.isLoading && !controller.webContainer.isCovered }
            await sleep(0.2)
            check(pageFocused(fresh), "…and keeps them once its page is on screen (\(responderName(window)))")
            await spaceReaches(fresh, "tab switched while painting")
            // A link from another app opens a tab: keys to it.
            let count = model.allTabs.count
            app.openExternal(url("/video?external"))
            _ = await until(3) { model.allTabs.count == count + 1 }
            let external = model.selectedTab
            _ = await until(5) { external?.isLoading == false }
            deactivate()
            activate(.commandTab, key: window)
            await sleep(0.2)
            check(external.map { pageFocused($0) } ?? false, "a link from another app: its tab has the keys (\(responderName(window)))")
            if let external { await spaceReaches(external, "link from another app"); model.close(external) }
            model.close(fresh)
            model.select(video)
            await sleep(0.1)
        }

        /// The user was in the address field / find bar: coming back restores that, not the page.
        func chromeField() async {
            becomeKey(window)
            window.makeFirstResponder(video.webView)
            // Find bar (both layouts).
            controller.showFindBar(nil)
            await sleep(0.1)
            let findEditor = window.firstResponder
            check(findEditor is NSTextView, "find field focused")
            deactivate()
            activate(.spaceSwitch, key: window)
            check(window.firstResponder === findEditor, "find field kept on return (\(responderName(window)))")
            deactivate()
            window.makeFirstResponder(nil)   // lost while away
            activate(.commandTab, key: window)
            check(isEditing(controller.webContainer.findBar.field), "find field lost while away → restored, not the page (\(responderName(window)))")
            controller.webContainer.hideFindBar()
            window.makeFirstResponder(video.webView)
            await sleep(0.3)
            if let brave = controller.chrome as? BraveChrome {
                brave.focusAddressBar()
                await sleep(0.05)
                check(isEditing(brave.toolbar.omnibox.field), "address field focused")
                deactivate()
                activate(.dock, key: window)
                check(isEditing(brave.toolbar.omnibox.field), "address field kept on return (\(responderName(window)))")
                deactivate()
                window.makeFirstResponder(nil)
                activate(.spaceSwitch, key: window)
                check(isEditing(brave.toolbar.omnibox.field), "address field lost while away → restored (\(responderName(window)))")
                window.makeFirstResponder(video.webView)
                await sleep(0.05)
                // A stale memory never wins later: the page had the keys when Kite left.
                deactivate()
                window.makeFirstResponder(nil)
                activate(.spaceSwitch, key: window)
                check(pageFocused(video), "page focused when Kite left → the page, not an old field (\(responderName(window)))")
            } else {
                controller.openCommandBar(nil)
                await sleep(0.2)
                let editor = window.firstResponder
                check(editor is NSTextView && controller.commandBarView != nil, "command bar field focused")
                deactivate()
                activate(.spaceSwitch, key: window)
                check(window.firstResponder === editor || controller.commandBarView == nil, "command bar keeps the keys on return, or closed with Kite (\(responderName(window)))")
                controller.dismissCommandBar(restoreFocus: true, animated: false)
                await sleep(0.1)
                check(pageFocused(video), "command bar closed → the page")
            }
        }

        func isEditing(_ field: NSTextField) -> Bool {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
            return editor.delegate as? NSTextField === field
        }

        /// Split view: the pane that had the keys gets them back.
        func split() async {
            becomeKey(window)
            controller.splits.makeSplit(video, docsTab, focus: video)
            await sleep(0.3)
            guard controller.splitsIfLoaded?.visible != nil else { check(false, "split shown"); return }
            model.select(video)
            window.makeFirstResponder(video.webView)
            await sleep(0.05)
            check(pageFocused(video), "split: focused pane's page has the keys after the split (\(responderName(window)))")
            deactivate()
            window.makeFirstResponder(nil)
            activate(.spaceSwitch, key: window)
            check(pageFocused(video), "split: focus lost while away → the focused pane (\(responderName(window)))")
            await spaceReaches(video, "split")
            model.select(docsTab)
            window.makeFirstResponder(docsTab.webView)
            deactivate()
            window.makeFirstResponder(nil)
            activate(.commandTab, key: window)
            check(pageFocused(docsTab), "split: the other pane when it had the keys (\(responderName(window)))")
            controller.closeSplitView(nil)
            await sleep(0.3)
            model.select(video)
            await sleep(0.1)
            window.makeFirstResponder(video.webView)
        }

        /// Peek: its page gets the keys back.
        func peek() async {
            becomeKey(window)
            let preview = Tab(url: url("/video?peek"))
            preview.owner = model
            let webView = preview.makeWebView()
            controller.showPeek(preview, opener: video)
            _ = await until(3) { !preview.isLoading && webView.url != nil }
            await sleep(0.2)
            window.makeFirstResponder(webView)
            deactivate()
            window.makeFirstResponder(nil)
            activate(.spaceSwitch, key: window)
            check(window.firstResponder === webView, "Peek: focus lost while away → the Peek's page (\(responderName(window)))")
            await spaceReaches(preview, "Peek")
            controller.closePeek(animated: false)
            await sleep(0.2)
            window.makeFirstResponder(video.webView)
        }

        /// The presentation window keeps the page as first responder.
        func pageFullscreen() async {
            guard let webView = video.webView else { return }
            becomeKey(window)
            window.makeFirstResponder(webView)
            func active() async -> String {
                await js(webView, "return document.activeElement && (document.activeElement.id || document.activeElement.localName)")
            }
            _ = await js(webView, "document.activeElement.blur(); return 1")
            _ = await js(webView, "await document.getElementById('player').requestFullscreen(); await new Promise(r => setTimeout(r, 200)); return 1")
            guard await until(3, { PageFullscreen.shared.isFullscreen(webView) && (webView.window as? FullscreenWindow)?.isVisible == true }), let takeover = webView.window else {
                check(false, "page fullscreen window (\(String(describing: webView.window.map { type(of: $0) })))"); return
            }
            let entered = await active()
            check(entered == "body" && takeover.firstResponder === webView,
                  "entering page fullscreen keeps the page's focus where it was (not its first input: \(entered))")
            becomeKey(takeover)
            deactivate(takeover)
            takeover.makeFirstResponder(nil)
            activate(.spaceSwitch, key: takeover)
            check(takeover.firstResponder === webView, "page fullscreen: focus lost while away → the page (\(responderName(takeover)))")
            await spaceReaches(video, "page fullscreen")
            // Reactivating with no key window repairs the fullscreen browser window.
            deactivate(takeover)
            takeover.makeFirstResponder(nil)
            activate(.noKeyWindow, key: nil)
            check(kite.testKeyWindow === takeover && takeover.firstResponder === webView, "page fullscreen, no key window: its window becomes key with the page")
            PageFullscreen.shared.exit(in: window)
            _ = await until(3) { webView.window === window }
            await sleep(0.4)
            becomeKey(window)
            check(pageFocused(video), "leaving page fullscreen: the page keeps the keys (\(responderName(window)))")
        }

        /// Full screen, normal and edge to edge: a swipe there takes the keyboard from whichever app has it, also when
        /// macOS turns the first requests down or the swipe is still under way at the first look.
        func fullscreenSpace() async {
            guard !browserWindow.inFullScreenSpace else { return }
            for refusals in [0, 1, 4] {
                await swipe("fullscreen Space, \(refusals) refusals", refusals: refusals)
            }
            await swipe("fullscreen Space, a slow swipe", refusals: 0, slow: true)
            await swipe("fullscreen Space, Chromium-like lost focus", refusals: 1, loseFocus: true)

            // Another app's window in front there keeps the keyboard; so does an app on the other display.
            KeyboardFocus.testCovered = { _ in true }
            await swipe("fullscreen Space behind another app's window", refusals: 0, expected: false)
            KeyboardFocus.testCovered = { _ in false }
            becomeKey(window)
            deactivate()
            var asked = 0
            KeyboardFocus.testTakeKeyboard = { _, _ in asked += 1 }
            KeyboardFocus.testOnActiveSpace = { _ in true }
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
            await sleep(0.5)
            check(asked == 0, "a Space change on another display takes nothing from the app in use (\(asked))")
            await leaveSpaceTest()

            // A key press that finds the window itself focused still reaches the page.
            becomeKey(window)
            window.makeFirstResponder(nil)
            await spaceReaches(video, "focus lost with Kite in front")
        }

        private var browserWindow: BrowserWindow { controller.browserWindow }

        private func swipe(_ name: String, refusals: Int, slow: Bool = false, loseFocus: Bool = false, expected: Bool = true) async {
            let edge = EdgeFullScreen(browserWindow)
            browserWindow.edgeFullScreen = edge
            edge.cover(browserWindow.frame)   // in a test run: the state without a Space or a screen
            becomeKey(window)
            deactivate()
            if KeyboardFocus.testCovered == nil { KeyboardFocus.testCovered = { _ in false } }
            var left = refusals, asked = 0, there = false
            KeyboardFocus.testOnActiveSpace = { _ in there }
            KeyboardFocus.testTakeKeyboard = { [weak self] host, _ in
                asked += 1
                if left > 0 { left -= 1; return }
                KeyboardFocus.testActive = true
                self?.becomeKey(host)
            }
            let workspace = NSWorkspace.shared.notificationCenter
            workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)   // to the desktop
            await sleep(0.1)
            if loseFocus { window.makeFirstResponder(nil) }
            there = !slow
            workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)   // and back
            if slow { await sleep(0.2); there = true }
            let took = await until(expected ? 2 : 0.7) { KeyboardFocus.testActive == true && self.kite.testKeyWindow === self.window }
            check(took == expected && (expected || asked == 0), "\(name): Kite \(expected ? "takes" : "leaves") the keyboard (asked \(asked) times)")
            if expected { await spaceReaches(video, name) }
            await sleep(0.1)
            KeyboardFocus.testTakeKeyboard = nil
            KeyboardFocus.testOnActiveSpace = nil
            KeyboardFocus.testActive = true
            edge.finish()
            becomeKey(window)
        }

        private func leaveSpaceTest() async {
            KeyboardFocus.testTakeKeyboard = nil
            KeyboardFocus.testOnActiveSpace = nil
            KeyboardFocus.testCovered = nil
            KeyboardFocus.testActive = true
        }

        /// Several windows (several Spaces): the window in the current Space gets the keys,
        /// never one on another Space; the other window's focus is left alone.
        func windows() async {
            let other = app.openWindow(model: BrowserModel(isPrivate: false))
            let otherVideo = await open("/video?other", in: other)
            await sleep(0.2)
            guard let otherWindow = other.window else { return }
            otherWindow.makeFirstResponder(otherVideo.webView)
            becomeKey(otherWindow)
            // The user goes to the first window's Space; AppKit keeps the other one key.
            KeyboardFocus.testOnActiveSpace = { [weak self] w in w === self?.window }
            deactivate(otherWindow)
            window.makeFirstResponder(nil)
            activate(.spaceSwitch, key: otherWindow)
            check(kite.testKeyWindow === window && pageFocused(video),
                  "key window on another Space → this Space's window becomes key, its page focused (key \(kite.testKeyWindow === otherWindow ? "other" : "this"))")
            await spaceReaches(video, "two windows, two Spaces")
            check(otherWindow.firstResponder === otherVideo.webView, "the other window keeps its own focus")
            KeyboardFocus.testOnActiveSpace = nil
            // Closing the key window: AppKit makes the next one key; its page gets the keys.
            becomeKey(otherWindow)
            window.makeFirstResponder(nil)
            otherWindow.close()
            becomeKey(window)
            check(pageFocused(video), "closing another window: the next window's page has the keys (\(responderName(window)))")
            await sleep(0.2)
        }

        /// Agents' off-screen windows never become key; if AppKit left one key, the user's window takes over.
        func agentWindow() async {
            let agent = app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
            await sleep(0.2)
            guard let agentWindow = agent.window else { return }
            check(!agentWindow.canBecomeKey && !agentWindow.canBecomeMain && agentWindow.isKeyWindow,
                  "an agent's window can't become key (it still acts as key for its pages)")
            check(!KeyboardFocus.isEligibleKey(agentWindow) && KeyboardFocus.frontmostUserWindow() !== agentWindow, "…and is never picked for the user's keys")
            deactivate()
            activate(.spaceSwitch, key: agentWindow)
            check(kite.testKeyWindow === window && pageFocused(video), "agent window left key → the user's window becomes key with its page")
            await spaceReaches(video, "agent window around")
            agentWindow.close()
            await sleep(0.2)
            becomeKey(window)
        }

        // MARK: First mouse

        /// A click on a window that isn't key acts at once (AppKit's first-mouse path):
        /// the page, a tab, a toolbar button, the address field.
        func firstMouse() async {
            model.select(video)
            await sleep(0.1)
            window.makeFirstResponder(video.webView)
            deactivate()
            check(!window.isKeyWindow, "window not key")
            let page = video.webView!
            _ = await js(page, "clicks.length = 0; return 1")
            check(page.acceptsFirstMouse(for: nil), "the page accepts the first mouse")
            let center = page.convert(NSPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil)
            click(at: center)
            let clicks = await js(page, "await new Promise(r => setTimeout(r, 100)); return clicks.join(' ')")
            check(clicks.contains("mousedown@") && clicks.contains("click@"), "a click on an inactive window reaches the page in the same click (\(clicks))")
            check(pageFocused(video), "…and the page has the keys (\(responderName(window)))")
            // Chrome: every clickable part takes the first click.
            for (name, view) in chromeViews() {
                let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                guard let content = window.contentView, let hit = content.hitTest(content.convert(point, from: nil)) else {
                    check(false, "\(name) on screen"); continue
                }
                check(hit.acceptsFirstMouse(for: nil), "\(name) takes the first click (\(type(of: hit)))")
            }
            // A tab clicked in an inactive window.
            deactivate()
            if let point = tabPoint(docsTab) {
                click(at: point)
                check(await until(2) { model.selectedTab === docsTab }, "a tab clicked in an inactive window is selected in that click")
                await sleep(0.1)
                check(pageFocused(docsTab), "…with its page focused (\(responderName(window)))")
            }
            model.select(video)
            await sleep(0.1)
            if let brave = controller.chrome as? BraveChrome {
                deactivate()
                let field = brave.toolbar.omnibox.field
                click(at: field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil))
                await sleep(0.05)
                let editor = window.firstResponder as? NSTextView
                check(isEditing(field) && editor.map { $0.selectedRange().length == ($0.string as NSString).length && $0.string.count > 0 } == true,
                      "address field clicked in an inactive window: focused, whole URL selected (\(editor?.selectedRange().length ?? -1)/\(editor?.string.count ?? -1))")
                window.makeFirstResponder(video.webView)
            }
            becomeKey(window)
        }

        // MARK: Chrome geometry

        func click(at point: NSPoint) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                  pressure: type == .leftMouseUp ? 0 : 1) {
                    window.sendEvent(event)
                }
            }
        }

        func tabPoint(_ tab: Tab) -> NSPoint? {
            window.contentView?.layoutSubtreeIfNeeded()
            if let brave = controller.chrome as? BraveChrome {
                guard let f = brave.strip.frame(of: tab), f.width > 0 else { return nil }
                return brave.strip.convert(NSPoint(x: f.midX - 10, y: f.midY), to: nil)
            }
            if let arc = controller.chrome as? ArcChrome, let row = arc.sidebar.currentSpace?.row(for: tab), let superview = row.superview {
                row.scrollToVisible(row.bounds)
                return superview.convert(NSPoint(x: row.frame.midX - 20, y: row.frame.midY), to: nil)
            }
            return nil
        }

        /// A point on the chrome with nothing clickable: Arc's root beside the page card,
        /// Brave's empty tab strip.
        func chromeBackgroundPoint() -> NSPoint? {
            if let brave = controller.chrome as? BraveChrome {
                let strip = brave.strip!
                return strip.convert(NSPoint(x: strip.bounds.maxX - 40, y: strip.bounds.midY), to: nil)
            }
            let page = controller.webContainer
            let frame = page.convert(page.bounds, to: nil)
            return NSPoint(x: frame.maxX + 3, y: frame.midY)
        }

        func chromeViews() -> [(String, NSView)] {
            if let brave = controller.chrome as? BraveChrome {
                return [("back button", brave.toolbar.back), ("address field", brave.toolbar.omnibox.field), ("tab strip", brave.strip)]
            }
            if let arc = controller.chrome as? ArcChrome, let row = arc.sidebar.currentSpace?.row(for: video) {
                return [("sidebar tab", row)]
            }
            return []
        }
    }
}
#endif
