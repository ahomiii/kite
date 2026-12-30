#if DEBUG
import AppKit
import WebKit

extension WindowRegression {
    static let focus: [RegressionCase] = [
        RegressionCase("364373a5 history-row-of-open-tab", "The history row of a page that is also open was missing from the suggestions") { t in
            let model = t.window().model
            let word = "opentab" + UUID().uuidString.prefix(8).lowercased()
            let url = URL(string: "https://\(word).example/start")!
            HistoryStore.shared.recordVisit(url: url, title: "Start")
            let open = Tab(url: url, title: "Start", isPrivate: false)
            model.insert(open, select: false)
            var rows: [Suggestion] = []
            let engine = SuggestionEngine()
            engine.query(word, model: model, includeTabs: true) { rows = $0 }
            t.check(await t.until(3) { rows.contains { $0.kind == .history && $0.url == url } }, "the history row is there")
            t.check(rows.contains { $0.kind == .openTab && $0.tab === open }, "beside the row of the open tab")
        },
        RegressionCase("3a4a2eb9 back-goes-to-kite", "Back, Forward and Stop in the menu were answered by the page view instead of Kite") { t in
            let port = await t.pages("<!doctype html><title>p</title>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let page = tab.webView else { return }
            window.window?.makeFirstResponder(page)
            let items = MenuKeys.items(in: NSApp.mainMenu)
            for title in ["Back", "Forward", "Stop"] {
                guard let action = items.first(where: { $0.title.hasPrefix(title) && $0.target == nil })?.action else { t.check(false, "\(title) in the menu"); continue }
                var responder: NSResponder? = page
                while let next = responder, !next.responds(to: action) { responder = next.nextResponder }
                t.check(responder === window, "\(title) reaches the browser window", responder.map { "\(type(of: $0))" } ?? "nobody")
            }
        },
        RegressionCase("4ee4d997 focus-ring-whole", "The address bar's focus ring was cut to half its width") { t in
            t.use(.brave)
            let window = t.window()
            _ = window.model.newTab(url: URL(string: "about:blank"))
            guard let bar = (window.chrome as? BraveChrome)?.toolbar.omnibox, let toolbar = bar.superview else { t.check(false, "address bar"); return }
            /// The colour half a point outside the bar's left edge.
            @MainActor func edge() -> NSColor? {
                window.window?.contentView?.layoutSubtreeIfNeeded()
                toolbar.displayIfNeeded()
                bar.displayIfNeeded()
                let size = toolbar.bounds.size
                guard let layer = toolbar.layer,
                      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                      let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return nil }
                context.scaleBy(x: 2, y: 2)
                layer.render(in: context)
                let y = toolbar.isFlipped ? size.height - bar.frame.midY : bar.frame.midY
                return bitmap.colorAt(x: Int((bar.frame.minX - 0.5) * 2), y: Int((size.height - y) * 2))
            }
            window.window?.makeFirstResponder(nil)
            let plain = edge()
            bar.focus()
            guard t.check(bar.isFocused, "the address bar has the focus") else { return }
            let ringed = edge()
            @MainActor func distance(_ a: NSColor?, _ b: NSColor?) -> CGFloat {
                guard let a, let b else { return 0 }
                return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
            }
            t.check(distance(plain, ringed) > 0.15, "the ring is drawn outside the bar's edge", "\(String(describing: plain)) → \(String(describing: ringed))")
        },
        RegressionCase("53bcf130 keys-reach-chromium-page", "Keys did not reach a Chromium page until it was clicked", engine: .chromium, timeout: 30) { t in
            let port = await t.pages("<!doctype html><title>p</title><body>keys<script>addEventListener('keydown', e => window.pressed = e.key)</script>")
            let window = t.window()
            guard let first = await t.tab("http://127.0.0.1:\(port)/a", in: window), let second = await t.tab("http://127.0.0.1:\(port)/b", in: window) else { return }
            @MainActor func pageHasKeys(_ tab: Tab) -> Bool {
                guard let view = tab.webView as? ChromiumWebView, let responder = window.window?.firstResponder as? NSView else { return false }
                return responder !== view && responder.isDescendant(of: view)
            }
            @MainActor func press(_ tab: Tab, _ what: String) async {
                t.check(await t.until(3) { pageHasKeys(tab) }, "\(what): the page's own view has the keyboard",
                        window.window?.firstResponder.map { "\(type(of: $0))" } ?? "nobody")
                // On screen in the engine too: a person's key comes later than the switch.
                for _ in 0..<40 {
                    if !window.webContainer.isCovered, await t.js(tab, "document.visibilityState") as? String == "visible" { break }
                    await t.sleep(0.05)
                }
                await t.sleep(0.15)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: "j",
                                                       charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38) else { continue }
                    window.window?.sendEvent(event)
                }
                var got: String?
                for _ in 0..<40 where got == nil { got = await t.js(tab, "window.pressed") as? String; await t.sleep(0.05) }
                t.equal(got, "j", "\(what): the page gets the key")
            }
            window.model.select(first)
            await press(first, "tab switch")
            window.model.select(second)
            await press(second, "second tab switch")
            second.load(URL(string: "http://localhost:\(port)/c")!)
            guard t.check(await t.until(8) { second.committedURL?.host == "localhost" && second.webView?.isLoading == false }, "another site loads") else { return }
            await press(second, "after a cross-site load")
        },
        RegressionCase("63761a26 suggestion-below-popup", "The down arrow selected suggestions below the rows on screen") { t in
            t.use(.brave)
            let window = t.window()
            _ = window.model.newTab(url: URL(string: "about:blank"))
            guard let bar = (window.chrome as? BraveChrome)?.toolbar.omnibox else { t.check(false, "address bar"); return }
            bar.focus()
            guard let editor = bar.field.currentEditor() as? NSTextView else { t.check(false, "the field is being edited"); return }
            editor.string = "row"
            let edit = bar.beginEdit("row")
            bar.apply((0..<15).map { Suggestion(kind: .search, title: "row \($0)", subtitle: "", url: URL(string: "https://example.test/\($0)")) },
                      typed: "row", generation: edit, complete: false)
            guard t.check(bar.isPopupVisible, "the suggestions show") else { return }
            for _ in 0..<20 { _ = bar.control(bar.field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))) }
            let rows = window.window?.childWindows?.compactMap { $0 as? BraveOmniboxPopup }.first?.count ?? 0
            t.check(rows > 0 && rows < 15, "fewer rows than suggestions", "\(rows)")
            t.equal(bar.testSelectedIndex, rows - 1, "the last row on screen is the last one selected")
        },
        RegressionCase("8f0bf5d2 first-click-counts", "The first click in an inactive window did nothing on some controls") { t in
            t.use(.brave)
            let window = t.window()
            _ = window.model.newTab(url: URL(string: "about:blank"))
            SessionRestoreBar.show(in: window, tabs: 2)
            let find = window.webContainer.findBar
            window.webContainer.showFindBar()
            var views: [(String, NSView?)] = [("find bar", find), ("restore bar", window.webContainer.infobar)]
            let brave = window.chrome as? BraveChrome
            views += [("toolbar", brave?.toolbar), ("bookmarks bar", brave?.bookmarksBar)]
            for (name, view) in views { t.check(view?.acceptsFirstMouse(for: nil) == true, "\(name) takes the first click") }
            t.use(.arc)
            _ = window.model.newTab(url: URL(string: "about:blank?second"))
            window.window?.contentView?.layoutSubtreeIfNeeded()
            let content = window.window?.contentView
            let rows: [(String, NSView?)] = [("New Tab", t.views(ArcNewTabRow.self, in: content).first), ("Clear", t.views(ArcClearButton.self, in: content).first)]
            for (name, view) in rows {
                t.check(view?.acceptsFirstMouse(for: nil) == true, "\(name) takes the first click")
                t.check(view?.mouseDownCanMoveWindow == false, "a click on \(name) doesn't drag the window")
            }
        },
        RegressionCase("c2446b9a enter-confirms-dialog", "Enter cancelled a dialog in Kite's pages instead of confirming it", engine: .webkit) { t in
            let window = t.window()
            guard let tab = await t.tab("kite://bookmarks", in: window), let page = tab.webView else { return }
            window.window?.makeFirstResponder(page)
            let opened = await t.run(page, """
                window.answer = 'open';
                const field = Object.assign(document.createElement('input'), { value: 'name' });
                showDialog({ title: 'Rename', body: field, onOpen: () => field.focus() }).then(ok => window.answer = ok ? 'confirmed' : 'cancelled');
                return document.activeElement === field ? 'open' : 'no focus'
                """)
            guard t.check(opened == "open", "the dialog opens", opened) else { return }
            await t.keyboard().press(ShortcutSelfTest.Runner.key("\r", []), in: window.window)
            var answer = "open"
            for _ in 0..<40 where answer == "open" { answer = await t.run(page, "return window.answer"); await t.sleep(0.05) }
            t.equal(answer, "confirmed", "Enter")
        },
        RegressionCase("fcebbcc4 esc-opens-task-manager", "Esc in a page that ignored it opened the Task Manager", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>p</title><script>addEventListener('keydown', e => window.pressed = e.key)</script>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let page = tab.webView else { return }
            window.window?.makeFirstResponder(page)
            guard let item = MenuKeys.items(in: NSApp.mainMenu).first(where: { $0.action == #selector(FeatureCommands.showTaskManager(_:)) }) else {
                t.check(false, "Task Manager in the menu"); return
            }
            let probe = ShortcutSelfTest.Probe(), target = item.target, action = item.action
            (item.target, item.action) = (probe, #selector(ShortcutSelfTest.Probe.fire(_:)))
            t.afterwards { (item.target, item.action) = (target, action) }
            let keys = t.keyboard()
            var esc = ShortcutSelfTest.Runner.key("\u{1b}", [])
            esc.hardware = true
            await keys.press(esc, in: window.window, settle: 0.4)
            t.equal(await t.js(tab, "window.pressed") as? String, "Escape", "the page sees the key")
            t.equal(probe.fired, 0, "Esc alone")
            // The page hands an unused key back to the window, which AppKit then offers to the menu bar.
            for hardware in [true, false] {
                guard let event = hardware ? CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true).flatMap({ $0.flags = []; return NSEvent(cgEvent: $0) })
                    : NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
                                       charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { continue }
                window.window?.keyDown(with: event)
            }
            t.equal(probe.fired, 0, "an Esc nobody used")
            await keys.press(ShortcutSelfTest.Runner.key("\u{1b}", [.shift]), in: window.window)
            t.equal(probe.fired, 1, "Shift-Esc still opens it")
        },
        RegressionCase("3a4a2eb9 command-bar-from-full-screen", "Cmd-K did nothing visible while a page was full screen", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>p</title><div id=box>text</div>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let page = tab.webView else { return }
            window.window?.makeFirstResponder(page)
            await t.run(page, "await box.requestFullscreen()")
            guard t.check(await t.until(3) { page.window is FullscreenWindow }, "the page is full screen") else { return }
            await t.keyboard().press(ShortcutSelfTest.Runner.key("k"), in: page.window)
            t.check(await t.until(2) { !PageFullscreen.shared.isFullscreen(page) && page.window === window.window }, "Cmd-K leaves full screen")
            t.check(window.commandBar?.window === window.window && window.commandBar != nil, "the command bar shows")
        },
    ]
}
#endif
