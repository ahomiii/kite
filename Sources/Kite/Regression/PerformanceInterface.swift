#if DEBUG
import AppKit
import BlockerKit
import StackCapture
import WebKit

// Chrome, menus, launch and idle work.

/// Counts how often it is turned into a bitmap.
private final class CountingImage: NSImage {
    let drawn = PerfCount()
    override func cgImage(forProposedRect rect: UnsafeMutablePointer<NSRect>?, context: NSGraphicsContext?, hints: [NSImageRep.HintKey: Any]?) -> CGImage? {
        drawn.add()
        return super.cgImage(forProposedRect: rect, context: context, hints: hints)
    }
}

/// Takes the keys of a window that is never on screen (nothing beeps).
private final class KeySink: NSView {
    var keys = 0
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { keys += 1 }
}

extension PerformanceRegression {
    static let interface: [RegressionCase] = [
        RegressionCase("15a251a5 favicon-drawn-once", "Every tab's icon was drawn again at each change of the tab strip") { t in
            let icon = CountingImage(size: NSSize(width: 16, height: 16))
            icon.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 16, height: 16).fill(); icon.unlockFocus()
            let tab = Tab(url: nil, isPrivate: false)
            tab.favicon = icon
            let layer = BraveTabLayer(tab: tab)
            layer.frame = CGRect(x: 0, y: 0, width: 200, height: 32)
            layer.fill()
            let once = icon.drawn.value
            t.check(once > 0, "the icon is drawn for the tab")
            for _ in 0..<10 { layer.update(all: true); layer.update(field: .favicon); layer.update(field: .loading) }
            t.equal(icon.drawn.value, once, "thirty changes of the strip draw it no more")
            let other = CountingImage(size: NSSize(width: 16, height: 16))
            other.lockFocus(); NSColor.blue.setFill(); NSRect(x: 0, y: 0, width: 16, height: 16).fill(); other.unlockFocus()
            tab.favicon = other
            layer.update(field: .favicon)
            t.check(other.drawn.value > 0, "a new icon is")
        },

        RegressionCase("15a251a5 lazy-bookmark-menus", "Opening the bookmarks menu built every submenu and icon at once") { t in
            let window = t.window(), menu = NSMenu()
            let folders = (0..<50).map { folder in
                BookmarkStore.Node(title: "Folder \(folder)", url: nil, children: (0..<100).map {
                    BookmarkStore.Node(title: "Page \($0)", url: URL(string: "https://f\(folder)-\($0).kite-regression.example/"))
                })
            }
            AppMenu.addBookmarks(folders, to: menu, controller: window)
            let subs = menu.items.compactMap(\.submenu)
            t.equal(subs.count, 50, "a submenu per folder")
            t.equal(subs.reduce(0) { $0 + $1.items.count }, 0, "nothing in them before one opens")
            guard let first = subs.first else { return }
            first.delegate?.menuNeedsUpdate?(first)
            t.equal(first.items.count, 100, "the one that opens is filled")
            t.equal(subs.dropFirst().reduce(0) { $0 + $1.items.count }, 0, "the others stay empty")
        },

        RegressionCase("15a251a5 new-tab-page-freed", "The New Tab page of a closed window stayed in memory") { t in
            var refs: [PerfWeak<NSView>] = []
            for _ in 0..<2 {
                let controller = t.app.openWindow(model: BrowserModel(isPrivate: false))
                let tab = controller.model.newTab(url: nil)
                refs.append(PerfWeak(NewTabPages.view(for: tab, controller: controller)))
                t.check(refs.last?.object != nil, "the window has a New Tab page")
                await t.sleep(0.1)
                controller.window?.close()
            }
            t.check(await t.until(4) { refs.allSatisfy { $0.object == nil } }, "closed windows' pages are freed", "\(refs.filter { $0.object != nil }.count) alive")
        },

        RegressionCase("e9393900 dead-observers", "Closed windows and panels left their observers in the stores") { t in
            final class Owner {}
            final class Captured {}
            var owner: Owner? = Owner(), captured: Captured? = Captured()
            let freed = PerfWeak(captured), calls = PerfCount()
            BookmarkStore.shared.observe(owner!) { [captured] in _ = captured; calls.add() }
            captured = nil
            let url = URL(string: "https://observers.kite-regression.example/")!
            t.afterwards { BookmarkStore.shared.remove(url: url) }
            BookmarkStore.shared.add(url: url, title: "One")
            t.equal(calls.value, 1, "an observer hears of a change")
            owner = nil
            BookmarkStore.shared.remove(url: url)
            t.check(calls.value == 1 && freed.object == nil, "one whose owner is gone is dropped, with what it held", "\(calls.value) calls")
            // Real windows, in both layouts: none adds itself to the stores for good.
            let preset = Preferences.shared.interface, bar = Preferences.shared.showBookmarksBar
            t.afterwards { Preferences.shared.interface = preset; Preferences.shared.showBookmarksBar = bar }
            Preferences.shared.showBookmarksBar = true
            @MainActor func handlers() -> Int { BookmarkStore.shared.onChange.count + DownloadManager.shared.onChange.count + ReadingList.shared.onChange.count }
            @MainActor func windows() async {
                for layout in Interface.allCases {
                    Preferences.shared.interface = layout
                    let controller = t.app.openWindow(model: BrowserModel(isPrivate: false))
                    await t.sleep(0.05)
                    controller.window?.close()
                }
            }
            await windows()   // what registers once per run
            let before = handlers()
            for _ in 0..<3 { await windows() }
            t.equal(handlers(), before, "opening and closing windows leaves no handler behind")
        },

        RegressionCase("f5e3fc4c password-bubble-freed", "The password bubble's event monitor and window were never released") { t in
            let controller = t.window()
            @MainActor func request() -> PasswordSaveRequest {
                PasswordSaveRequest(origin: SiteOrigin(string: "https://bubble.kite-regression.example")!, username: "u", password: "p", mode: .save, webView: nil)
            }
            PasswordUI.showSavePrompt(request(), controller: controller)
            let bubble = PerfWeak(PasswordUI.prompt), panel = PerfWeak(PasswordUI.prompt?.panel)
            t.check(bubble.object != nil && panel.object != nil, "a bubble opens")
            PasswordUI.prompt?.close()
            t.check(await t.until(3) { bubble.object == nil && panel.object == nil }, "closed, the bubble and its panel are gone",
                    "bubble \(bubble.object != nil), panel \(panel.object != nil)")
            // Left open when its window closes.
            let other = t.app.openWindow(model: BrowserModel(isPrivate: false))
            PasswordUI.showSavePrompt(request(), controller: other)
            let left = PerfWeak(PasswordUI.prompt)
            t.check(left.object != nil, "another opens")
            other.window?.close()
            t.check(await t.until(3) { left.object == nil }, "a window takes its bubble along")
            PasswordUI.prompt?.close()
        },

        RegressionCase("f5e3fc4c task-manager-rows", "Closed tabs lived on in the Task Manager's rows", engine: .webkit) { t in
            let port = await t.pages("<title>row</title>row"), window = t.window()
            var tab = await t.tab("http://127.0.0.1:\(port)/", in: window)
            let gone = PerfWeak(tab)
            TaskManager.shared.show()
            @MainActor func panel() -> NSWindow? { NSApp.windows.first { $0.title == "Task Manager" } }
            t.afterwards { panel()?.close() }
            await t.sleep(0.3)
            // No further sample: what the last one listed is what counts.
            let shown = panel()?.isVisible == true
            t.check(shown, "the Task Manager is open")
            if let tab { window.model.close(tab) }
            tab = nil
            window.model.newTab(url: nil)
            t.check(await t.until(1.2) { gone.object == nil }, "a closed tab is freed while it is open")
        },

        RegressionCase("f5e3fc4c hidden-space-rows", "Tabs closed in a space that isn't shown stayed in memory with their rows") { t in
            let preset = Preferences.shared.interface
            t.afterwards { Preferences.shared.interface = preset }
            Preferences.shared.interface = .arc
            let window = t.window(), model = window.model
            model.newTab(url: nil)
            var tab: Tab? = model.newTab(url: URL(string: "http://127.0.0.1:1/"), select: false)
            let gone = PerfWeak(tab)
            await t.sleep(0.2)   // its row is made
            model.addSpace(name: "Other", icon: "")
            model.newTab(url: nil)
            await t.sleep(0.3)
            t.check(model.currentSpace.tabs.contains { $0 === tab } == false, "another space is shown")
            if let tab { model.close(tab) }
            tab = nil
            t.check(await t.until(2) { gone.object == nil }, "a tab closed in the hidden space is freed")
        },

        RegressionCase("eadc90a7 address-fields-typed", "Each ⌘L, ⌘T or ⌘K built a hidden one-time-code window on the main thread") { t in
            let window = t.window(isPrivate: true)
            var fields: [(String, NSTextField)] = [("address bar", BraveOmniboxField(frame: .zero)), ("command bar", CommandField(frame: .zero))]
            @MainActor func search(_ view: NSView) -> NSTextField? {
                for sub in view.subviews { if let field = sub as? NSTextField, field.isEditable { return field }; if let found = search(sub) { return found } }
                return nil
            }
            if let field = search(PrivateNewTabPage(controller: window)) { fields.append(("private New Tab page", field)) }
            t.equal(fields.count, 3, "the three fields")
            for (name, field) in fields { t.check(field.contentType == .addressField, "\(name): declared as an address", "\(String(describing: field.contentType))") }
        },

        RegressionCase("f1d9493e plain-key-skips-menus", "A plain key the page ignored had the whole menu bar built, tens of ms before F went full screen") { t in
            let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let sink = KeySink()
            window.contentView = sink
            window.makeFirstResponder(sink)
            @MainActor func key(_ text: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 3)
            }
            guard window.windowNumber > 0, let plain = key("f"), let command = key("f", .command) else { t.check(false, "key events"); return }
            // AppKit looks through the menu bar for every key it is passed.
            var passed = 0
            for _ in 0..<2 { KiteApplication.handle(plain, in: NSApp) { _ in passed += 1 } }   // the user's, then WebKit handing it back
            t.check(passed == 1 && sink.keys == 1, "handed back, a plain key goes straight to the window", "to AppKit \(passed), to the window \(sink.keys)")
            passed = 0
            for _ in 0..<2 { KiteApplication.handle(command, in: NSApp) { _ in passed += 1 } }
            t.equal(passed, 2, "a shortcut still reaches the menus")
        },

        RegressionCase("90184ce9 launch-warm-up", "The launch waited on the main thread for OpenGL's renderers and the Writing Tools library", engine: .webkit, timeout: 60) { t in
            // The main thread stands still in `main`: what is loaded by then, another thread loaded.
            let report = await t.pausedLaunch(t.folder()) { pid in
                await t.sleep(1.5)
                return await t.sample(pid)
            } ?? ""
            guard t.check(report.contains("pauseForProfilerIfRequested"), "a launch held up in main", "\(report.count) bytes") else { return }
            t.check(report.contains("WritingToolsUI.framework"), "the Writing Tools library is loaded")
            t.check(report.contains("OpenGLRenderer") || report.contains("GLRendererFloat"), "so are OpenGL's renderers")
        },

        RegressionCase("ace653f6 idle-watchdog", "An idle Kite woke the CPU several times a second to look for freezes", engine: .webkit, timeout: 200) { t in
            await ContentBlocker.shared.whenSettled()
            let woken = PerfCount()
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in woken.add() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            t.afterwards { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            // Something else may wake the thread in one second, not in all of them; the watchdog of before did 4 times in each.
            var quietest = Int.max
            _ = await HealthMonitor.shared.freezes {
                for _ in 0..<60 where quietest > 2 {
                    let before = woken.value
                    await t.sleep(1)
                    quietest = min(quietest, woken.value - before)
                }
            }
            t.check(quietest <= 2, "with the watchdog on, an idle second passes with the main thread asleep", "\(quietest) times")
        },

        RegressionCase("c599258e watchdog-clock", "A Mac that had slept was counted as a freeze of hours") { t in
            // The clock that stops while the Mac sleeps: a stretch of work timed on it can't contain any sleep.
            var since: UInt64 = 0, now: UInt64 = 0
            _ = await HealthMonitor.shared.freezes {
                await t.sleep(0.05)
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { (since, now) = (kite_busy_since(), clock_gettime_nsec_np(CLOCK_UPTIME_RAW)); done.resume() }
                }
            }
            t.check(since > 0 && now >= since && now - since < 5_000_000_000, "work is timed on the uptime clock", "began \(since), now \(now)")
        },
    ]
}
#endif
