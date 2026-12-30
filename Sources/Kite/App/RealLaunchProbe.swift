#if DEBUG
import AppKit
import WebKit

/// Debug-only check of a NORMAL launch: Dock icon, the real menu bar, windows on
/// screen, the welcome, session and window-frame restore, links from other apps.
/// Self-tests run with `-KiteBackground YES` (an accessory app: no menu bar, no
/// Dock icon, windows off-screen), which once hid that no shortcut worked at all.
///
/// `scripts/real-launch-test.sh` starts Kite with `open -g -n` (never activated,
/// never frontmost) on a fresh data folder and `KITE_REAL_LAUNCH_PROBE=<phase>`:
///   first   the real menu bar and every key of the preset's map, the welcome,
///           the shortcuts as real NSEvents through NSApp.sendEvent (⌘T, ⌘W, ⌘L,
///           ⌘R, ⌘[, ⌘], ⌘1…9, ⌃Tab, ⌘F, ⌘, ⌘Y, ⌥⌘I, ⇧⌘T, ⌘N, ⇧⌘N, ⌘+/−/0,
///           F for video…), the Dock menu; leaves a session, then quits with ⌘Q.
///   second  the same folder again: no welcome, the windows, tabs and frames
///           restored, a link from another app, hold-to-quit, quits with ⌘Q.
///   url     a cold launch by `open -a Kite <url>`: the page opens, quits with ⌘Q.
/// Kite must never take the user's focus or screen, so while the probe runs,
/// `NSApp.activateKite()`, macOS full screen and the "Hold ⌘Q" notice are counted
/// instead of done, and keystrokes use `KiteApplication.testKeyWindow` as the key
/// window (an app that isn't active has none). Everything else is the real app.
/// The same probe runs in background mode (`-KiteBackground YES`) to compare.
/// Prints "  ok …" / "  FAIL …" per check and "REAL LAUNCH <phase> <preset>: n passed, m failed".
@MainActor
enum RealLaunchProbe {
    /// `KITE_REAL_LAUNCH_PROBE=<phase>` (environment) or `-KiteRealLaunchProbe <phase>`.
    nonisolated static let phase: String? = ProcessInfo.processInfo.environment["KITE_REAL_LAUNCH_PROBE"]
        ?? UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["KiteRealLaunchProbe"] as? String
    nonisolated static var isRunning: Bool { phase != nil }

    /// Recorded instead of done while the probe runs (they would take focus / the screen).
    static var activationRequests = 0
    static var systemFullScreenRequests = 0
    static var quitNoticeRequests = 0

    static func runIfRequested(_ app: AppDelegate) {
        guard let phase, !AgentHeadless.requested else { return }
        Task { @MainActor in
            let probe = Probe(app, phase: phase)
            await probe.run()
        }
    }

    /// What the first launch leaves for the second one to find.
    struct Expected: Codable {
        struct Window: Codable { var frame: String; var urls: [String]; var selected: String }
        var windows: [Window]
    }

    @MainActor final class Probe {
        let app: AppDelegate
        let phase: String
        let runner: ShortcutSelfTest.Runner
        let background = AppDelegate.isTestBackground
        let preset = Preferences.shared.interface
        var kite: KiteApplication { NSApp as! KiteApplication }
        let dataDir = LaunchArguments.string("KiteDataDir").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        var expectedFile: URL? { dataDir?.appendingPathComponent("real-launch-expected.json") }

        init(_ app: AppDelegate, phase: String) {
            self.app = app
            self.phase = phase
            runner = ShortcutSelfTest.Runner(app)
            runner.preset = preset
            runner.perPreset.append((preset.title, 0, 0))
        }

        func check(_ condition: Bool, _ name: String) { runner.check(condition, name) }
        func info(_ text: String) { print("  info \(text)") }
        func until(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool { await runner.until(timeout, condition) }
        func section(_ name: String) { runner.focusLabel = name; print("- \(name)") }

        func run() async {
            print("Real launch probe: \(phase), \(preset.title), \(background ? "background (-KiteBackground YES)" : "normal launch")")
            fflush(stdout)
            QuitConfirmation.shared.terminate = { [weak self] in self?.runner.terminated += 1 }
            Preferences.shared.searchSuggestions = false
            let pasteboards = (NSPasteboard.general.changeCount, NSPasteboard(name: .find).changeCount)
            await launchState()
            switch phase {
            case "first": await firstLaunch()
            case "second": await secondLaunch()
            case "url": await urlLaunch()
            default: check(false, "known phase (first, second, url): \(phase)")
            }
            section("user's pasteboards")
            check((NSPasteboard.general.changeCount, NSPasteboard(name: .find).changeCount) == pasteboards,
                  "the user's clipboard and find text were not touched")
            await quitForReal()
        }

        // MARK: Launch state (every phase)

        static let expectedMenus = ["File", "Edit", "View", "History", "Bookmarks", "Profiles", "Tab", "Window", "Help"]

        var menuInstalled: Bool {
            MenuKeys.items(in: NSApp.mainMenu).contains { $0.action == #selector(AppDelegate.quitKite(_:)) && $0.keyEquivalent == "q" }
        }

        func launchState() async {
            section("launch")
            check(await until(5) { menuInstalled }, "the real main menu is installed (Kite ▸ Quit ⌘Q)")
            let policy = NSApp.activationPolicy()
            check(policy == .regular, "a regular app: Dock icon and menu bar (policy \(policy.rawValue))")
            let titles = NSApp.mainMenu?.items.map(\.title) ?? []
            check(Array(titles.dropFirst()) == Self.expectedMenus, "menu bar: Kite, \(Self.expectedMenus.joined(separator: ", ")) (\(titles))")
            // Help is filled by macOS (its search field); lazy menus fill when opened.
            let empty = NSApp.mainMenu?.items.dropLast().filter { !($0.submenu is LazyMenu) && ($0.submenu?.items.count ?? 0) == 0 }.map(\.title) ?? []
            check(empty.isEmpty, "every menu has items \(empty)")
            let keyed = MenuKeys.items(in: NSApp.mainMenu).filter { !$0.keyEquivalent.isEmpty }
            check(keyed.count > 80, "the menus carry the shortcuts (\(keyed.count) keyed items)")
            check(NSApp.windowsMenu != nil && NSApp.windowsMenu === NSApp.mainMenu?.items.first { $0.title == "Window" }?.submenu,
                  "the Window menu is the app's windows menu")
            check(NSApp.servicesMenu != nil && NSApp.helpMenu != nil, "Services and Help menus are registered")
            // The first window: on screen, listed in the Window menu.
            check(await until(3) { !app.windows.isEmpty }, "a browser window opened")
            if let window = app.windows.first?.window {
                check(window.isVisible, "the window is visible")
                check(Self.onScreen(window), "the window is on a screen (\(NSStringFromRect(window.frame)))")
                check(await until(3) { Self.windowMenuLists(window) }, "the Window menu lists it (\(window.title.debugDescription), menu \(Self.windowMenuTitles))")
            }
            check(!NSApp.isActive, "Kite did not activate itself (\(RealLaunchProbe.activationRequests) activation requests recorded)")
            check(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), "Kite is not the frontmost app")
            // An app that isn't active has no key window: keystrokes use testKeyWindow.
            kite.testKeyWindow = nil
            info("key window while inactive: \(NSApp.keyWindow?.title ?? "none") (keystrokes use a stand-in key window)")
            // Behind the user's apps, AppKit runs no window animations (display link paused):
            // checks that wait for one are skipped then.
            if let window = app.windows.first?.window {
                info("window \(window.occlusionState.contains(.visible) ? "visible" : "covered by other apps (occluded)")")
                var done = false
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.05; window.animator().alphaValue = 0.99 }, completionHandler: { done = true })
                animates = await until(1) { done }
                window.alphaValue = 1
                info("AppKit window animations \(animates ? "run" : "are paused")")
            }
        }

        var animates = true
        var skipped: [String] = []
        func skip(_ name: String) {
            skipped.append(name)
            print("  skip [\(runner.focusLabel)] \(name) (needs the owner)")
        }

        static func windowMenuLists(_ window: NSWindow) -> Bool {
            NSApp.windowsMenu?.items.contains { $0.target === window && $0.title == window.title } == true
        }
        static var windowMenuTitles: [String] { NSApp.windowsMenu?.items.filter { $0.target is NSWindow }.map(\.title) ?? [] }

        /// Mostly inside some screen's visible area (background mode parks windows past the edge).
        static func onScreen(_ window: NSWindow) -> Bool {
            NSScreen.screens.contains { screen in
                let visible = screen.visibleFrame.intersection(window.frame)
                return visible.width * visible.height >= window.frame.width * window.frame.height * 0.9
            }
        }

        static func ignoreOcclusion(_ webView: WKWebView) {
            let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
            guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, selector, false)
            webView.isHidden = true   // WebKit re-reads its visibility when the view changes
            webView.isHidden = false
        }

        /// No focus taken during a section (checked after each one).
        func stillInBackground(_ name: String) {
            check(!NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(),
                  "Kite stayed in the background during \(name)")
        }

        // MARK: First launch

        func firstLaunch() async {
            await welcome()
            guard await runner.startServer() else { check(false, "test server starts"); return }
            section("menu")
            await runner.setUp()
            runner.menuBindings()
            runner.menuConflicts()
            runner.chromeMenuHints()
            runner.menuValidation()
            await runner.home()
            check(await until(3) { runner.window.title == runner.tabA.displayTitle && runner.tabA.displayTitle == "a2" },
                  "the window title follows the page (\(runner.window.title.debugDescription))")
            let all = ProcessInfo.processInfo.environment["KITE_REAL_LAUNCH_SECTIONS"] == "all"
            var sections: [(String, () async -> Void)] = [
                ("page", { await self.runner.pageKeys() }),
                ("probes", { await self.runner.probes() }),
                ("settings", { await self.settingsTab() }),
                ("inspector", { await self.inspector() }),
                ("plain F", { await self.plainF() }),
                ("full screen keys", { await self.fullScreenKeys() }),
                ("failed load", { await self.failedLoad() }),
                ("video", { await self.videoFullscreen() }),
                ("fullscreen", { await self.runner.fullscreenKeys() }),
                ("dock", { await self.dockMenu() }),
            ]
            if all {
                sections += [
                    ("scroll", { await self.runner.scrollingKeys() }),
                    ("text field", { await self.runner.focusedKeys(element: "field") }),
                    ("contenteditable", { await self.runner.focusedKeys(element: "editor") }),
                    ("address field", { await self.runner.addressFieldKeys() }),
                    ("find bar", { await self.runner.findBarKeys() }),
                    ("command bar", { await self.runner.commandBarKeys() }),
                    ("split view", { await self.runner.splitKeys() }),
                    ("peek", { await self.runner.peekKeys() }),
                    ("private window", { await self.runner.privateWindowKeys() }),
                    ("mouse", { await self.runner.mouseKeys() }),
                ]
            }
            // These close windows: last.
            sections += [
                ("quit", { await self.runner.quitKeys() }),
                ("other window", { await self.runner.otherWindowKeys() }),
                ("no window", { await self.runner.noWindowKeys() }),
            ]
            // KITE_REAL_LAUNCH_ONLY=video,quit: just those (debugging the probe).
            let only = ProcessInfo.processInfo.environment["KITE_REAL_LAUNCH_ONLY"]?.split(separator: ",").map(String.init)
            for (name, run) in sections where only?.contains(name) ?? true {
                section(name)
                if runner.controller == nil || runner.controller.window?.isVisible != true { await runner.setUp() }
                await run()
                stillInBackground(name)
            }
            section("session")
            await leaveSession()
        }

        /// First launch (`-KiteOnboarding YES` applies the first-run rule to a test folder):
        /// the welcome window, on screen, centered on the browser window; ⌘W closes it for good.
        func welcome() async {
            section("welcome")
            let shown = await until(5) { Onboarding.current?.window?.isVisible == true }
            check(shown, "the welcome opens on first launch")
            guard let controller = Onboarding.current, let window = controller.window else { return }
            // Kite's windows sit behind the user's apps (occluded), where WebKit treats the page
            // as hidden and never paints it. The user sees the window: so should the page.
            Self.ignoreOcclusion(controller.webView)
            check(controller.mode == .full && controller.firstLaunch, "it is the full first-run welcome")
            check(await until(5) { controller.isReady }, "its page painted")
            if animates {
                check(await until(2) { window.alphaValue > 0.99 }, "it faded in (alpha \(window.alphaValue))")
            } else {
                skip("it fades in: AppKit doesn't animate windows covered by other apps")
            }
            check(Self.onScreen(window), "it is on screen (\(NSStringFromRect(window.frame)))")
            if let browser = app.windows.first?.window {
                check(abs(window.frame.midX - browser.frame.midX) < 2, "centered on the browser window")
            }
            check(RealLaunchProbe.activationRequests > 0, "it asks to come to the front (NSApp.activate, recorded)")
            await runner.press(ShortcutSelfTest.Runner.key("w"), in: window)
            check(await until(2) { Onboarding.current == nil && !window.isVisible }, "⌘W closes the welcome")
            check(Onboarding.isCompleted, "closing it marks it done: not shown at the next launch")
            stillInBackground("the welcome")
        }

        /// ⌘, opens kite://settings as a tab of the window (reused on the next ⌘,).
        func settingsTab() async {
            await runner.home()
            let windows = NSApp.windows.filter(\.isVisible).count
            let tabs = runner.model.allTabs.count
            await runner.press(",")
            let opened = await until(3) { Settings.isSettings(runner.model.selectedTab?.url) }
            check(opened && runner.model.allTabs.count == tabs + 1, "⌘, opens Settings as a tab")
            check(NSApp.windows.filter(\.isVisible).count == windows, "no separate settings window")
            await runner.focusPage(runner.tabA)
            await runner.press(",")
            _ = await until(2) { Settings.isSettings(runner.model.selectedTab?.url) }
            check(runner.model.allTabs.filter { Settings.isSettings($0.url) }.count == 1, "⌘, again reuses the settings tab")
            for tab in runner.model.allTabs where Settings.isSettings(tab.url) { runner.model.close(tab) }
        }

        /// ⌥⌘I shows the Web Inspector for the page; again hides it.
        func inspector() async {
            await runner.home()
            guard let webView = runner.tabA.webView else { check(false, "page web view"); return }
            func visible() -> Bool {
                let selector = NSSelectorFromString("_inspector")
                guard webView.responds(to: selector), let inspector = webView.perform(selector)?.takeUnretainedValue() as? NSObject,
                      inspector.responds(to: NSSelectorFromString("isVisible")) else { return false }
                return inspector.value(forKey: "isVisible") as? Bool == true
            }
            await runner.press("i", [.command, .option])
            check(await until(4) { visible() }, "⌥⌘I opens the Web Inspector")
            await runner.focusPage(runner.tabA)
            await runner.press("i", [.command, .option])
            check(await until(4) { !visible() }, "⌥⌘I again closes it")
        }

        /// F on a page with a video: the player fills the window, which asks for macOS
        /// full screen (recorded, not done: it would take over the user's screen).
        func videoFullscreen() async {
            await runner.home()
            let tab = await runner.open("/video")
            guard let webView = tab.webView else { check(false, "video page"); return }
            await runner.focusPage(tab)
            let requests = RealLaunchProbe.systemFullScreenRequests
            await runner.press(ShortcutSelfTest.Runner.key("f", []), in: runner.window, settle: 0.3)
            let entered = await until(3) { PageFullscreen.shared.isFullscreen(webView) }
            check(entered, "F: the video fills the window")
            if !entered {
                info("video page: " + (await runner.js(webView, "return [document.visibilityState, document.hasFocus(), String(document.fullscreenElement && document.fullscreenElement.id), keys.join(' ')].join(', ')")) + ", first responder \(String(describing: runner.window.firstResponder.map { type(of: $0) }))")
            }
            check(RealLaunchProbe.systemFullScreenRequests == requests + 1, "…and the window asks for macOS full screen (recorded)")
            await runner.press(ShortcutSelfTest.Runner.key("\u{1b}", []), in: runner.window, settle: 0.3)
            check(await until(3) { !PageFullscreen.shared.isFullscreen(webView) }, "Esc leaves it")
            runner.model.close(tab)
        }

        /// macOS turns the View menu's Enter Full Screen into fn F (Globe F). A plain F
        /// (video full screen, typing) must not reach it: checked with keystrokes made like
        /// the window server's, through AppKit's own NSApp.sendEvent (no stand-in key window).
        /// (NSEvent.keyEvent's plain F does match it: tests press letters as CGEvents.)
        func plainF() async {
            guard let item = MenuKeys.items(in: NSApp.mainMenu).first(where: { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }) else {
                check(false, "View ▸ Enter Full Screen exists"); return
            }
            info("Enter Full Screen: \(item.keyEquivalentModifierMask.contains(.function) ? "fn " : "")\(MenuKeys.display(KeyStroke(item: item) ?? KeyStroke("", [])))")
            let probeTarget = ShortcutSelfTest.Probe()
            let (savedTarget, savedAction) = (item.target, item.action)
            item.target = probeTarget
            item.action = #selector(ShortcutSelfTest.Probe.fire(_:))
            defer { item.target = savedTarget; item.action = savedAction }
            let cg = CGEvent(keyboardEventSource: nil, virtualKey: ShortcutSelfTest.Runner.letterCodes["f"] ?? 3, keyDown: true)!
            cg.flags = []
            cg.setIntegerValueField(ShortcutSelfTest.Runner.windowNumberField, value: Int64(runner.window.windowNumber))
            kite.testKeyWindow = nil
            NSApp.sendEvent(NSEvent(cgEvent: cg)!)
            await runner.sleep(0.2)
            kite.testKeyWindow = runner.window
            check(probeTarget.fired == 0, "a plain F doesn't reach Enter Full Screen (AppKit's own key path)")
            await runner.home()
            await runner.press("l")
            _ = await until(2) { runner.addressFocused }
            await runner.press(ShortcutSelfTest.Runner.key("f", []), in: runner.window)
            let typed = (runner.window.firstResponder as? NSTextView)?.string ?? ""
            check(typed.hasSuffix("f") && probeTarget.fired == 0, "typing f in the address field types it (\(typed.debugDescription))")
            runner.resetFocusState()
        }

        /// View ▸ Enter Full Screen: Kite's ⌃⌘F and macOS's fn F (Globe F) both work.
        func fullScreenKeys() async {
            for (key, name) in [(ShortcutSelfTest.Runner.key("f", [.command, .control]), "⌃⌘F"),
                                (ShortcutSelfTest.Runner.key("f", [.function]), "fn F")] {
                await runner.home()
                let before = RealLaunchProbe.systemFullScreenRequests
                await runner.press(key, in: runner.window)
                check(await until(2) { RealLaunchProbe.systemFullScreenRequests == before + 1 }, "\(name) toggles macOS full screen (recorded)")
            }
        }

        /// A page that couldn't load (offline, server down) shows the error page; the
        /// page-first shortcuts (⌘L, ⌘, ⌘R) still work with the focus in it.
        func failedLoad() async {
            await runner.home()
            let tab = runner.model.newTab(url: URL(string: "http://127.0.0.1:9/kite-unreachable")!, select: true)
            _ = tab.makeWebView()
            _ = await until(5) { !tab.isLoading }
            await runner.sleep(0.5)
            await runner.focusPage(tab)
            await runner.press("l")
            check(await until(2) { runner.addressFocused }, "⌘L in a page that failed to load")
            runner.resetFocusState()
            await runner.focusPage(tab)
            let tabs = runner.model.allTabs.count
            await runner.press(",")
            check(await until(3) { Settings.isSettings(runner.model.selectedTab?.url) && runner.model.allTabs.count == tabs + 1 && runner.model.contains(tab) },
                  "⌘, in a page that failed to load opens Settings in a new tab (\(tabs) → \(runner.model.allTabs.count) tabs)")
            for other in runner.model.allTabs where Settings.isSettings(other.url) { runner.model.close(other) }
            runner.model.select(tab)
            await runner.focusPage(tab)
            let loads = tab.webView?.backForwardList.currentItem?.url
            await runner.press("r")
            _ = await until(2) { tab.isLoading }
            check(tab.webView != nil, "⌘R in a page that failed to load retries (\(loads?.absoluteString ?? "-"))")
            runner.model.close(tab)
        }

        /// The Dock icon's menu: New Window, New Private Window.
        func dockMenu() async {
            guard let menu = app.applicationDockMenu(NSApp) else { check(false, "Kite has a Dock menu"); return }
            let titles = menu.items.map(\.title)
            check(titles.contains("New Window") && titles.contains("New Private Window"), "the Dock menu has New Window and New Private Window (\(titles))")
            for (title, isPrivate) in [("New Window", false), ("New Private Window", true)] {
                guard let index = menu.items.firstIndex(where: { $0.title == title }) else { continue }
                let before = app.windows.count
                menu.performActionForItem(at: index)
                let opened = await until(2) { app.windows.count == before + 1 }
                check(opened && app.windows.last?.model.isPrivate == isPrivate, "Dock ▸ \(title) opens one")
                if opened, let new = app.windows.last, new !== runner.controller { new.window?.close() }
            }
        }

        /// Two windows with known tabs and frames and a private one (never restored),
        /// for the second launch.
        func leaveSession() async {
            for controller in app.windows { controller.window?.close() }
            _ = await until(2) { app.windows.isEmpty }
            guard let screen = NSScreen.main?.visibleFrame else { check(false, "a screen"); return }
            let frames = [
                NSRect(x: screen.minX + 41, y: screen.minY + 37, width: min(1003, screen.width - 120), height: min(701, screen.height - 90)).integral,
                NSRect(x: screen.minX + 97, y: screen.minY + 23, width: min(911, screen.width - 160), height: min(613, screen.height - 120)).integral,
            ]
            var expected = Expected(windows: [])
            for (index, frame) in frames.enumerated() {
                let controller = app.openWindow(model: BrowserModel(isPrivate: false), frame: frame)
                // The first window's pages are gone after the relaunch (like a site that is down, or
                // offline); the second one's are Kite's own pages, which load again.
                let urls = index == 0 ? ["/page/s1", "/page/s2", "/page/s3"].map { runner.url($0).absoluteString }
                    : ["bookmarks", "history"].map { "\(InternalPages.scheme)://\($0)" }
                let tabs = urls.map { controller.model.newTab(url: URL(string: $0)!, select: false) }
                for tab in controller.model.allTabs where !tabs.contains(where: { $0 === tab }) { controller.model.close(tab) }
                controller.model.select(tabs[1])
                _ = await until(3) { tabs[1].webView?.isLoading == false && !(controller.window?.title.isEmpty ?? true) }
                // The window's own order (Arc puts new tabs on top).
                let order = controller.model.allTabs.compactMap { $0.url?.absoluteString }
                check(Set(order) == Set(urls), "session fixture: window \(index + 1) has its tabs")
                expected.windows.append(.init(frame: NSStringFromRect(controller.window?.frame ?? frame), urls: order, selected: urls[1]))
            }
            let privateWindow = app.openWindow(model: BrowserModel(isPrivate: true))
            privateWindow.model.newTab(url: runner.url("/page/private"), select: true)
            check(app.windows.count == 3, "session fixture: 2 windows + a private one")
            if let file = expectedFile, let data = try? JSONEncoder().encode(expected) { try? data.write(to: file) }
            kite.testKeyWindow = app.windows.first?.window
        }

        // MARK: Second launch

        func secondLaunch() async {
            section("relaunch")
            await runner.sleep(2.5)   // the welcome would be up by now (Features.didFinishLaunching)
            check(Onboarding.current == nil, "no welcome on the second launch")
            guard let file = expectedFile, let data = try? Data(contentsOf: file),
                  let expected = try? JSONDecoder().decode(Expected.self, from: data) else {
                check(false, "the first launch left its session fixture"); return
            }
            let normal = app.windows.filter { !$0.model.isPrivate }
            check(normal.count == expected.windows.count, "\(expected.windows.count) windows restored (\(normal.count))")
            check(!app.windows.contains { $0.model.isPrivate }, "the private window is not restored")
            let browserWindows = NSApp.windows.filter { $0.windowController is BrowserWindowController }
            check(browserWindows.count == app.windows.count, "no extra windows from AppKit's own restoration (\(browserWindows.count))")
            for (index, record) in expected.windows.enumerated() {
                guard let controller = normal.first(where: { $0.model.allTabs.first?.url?.absoluteString == record.urls.first }) else {
                    check(false, "window \(index + 1) restored with its tabs"); continue
                }
                let urls = controller.model.allTabs.compactMap { $0.url?.absoluteString }
                check(urls == record.urls, "window \(index + 1): its tabs in order (\(urls.count) of \(record.urls.count))")
                check(controller.model.selectedTab?.url?.absoluteString == record.selected, "window \(index + 1): its selected tab")
                let frame = controller.window?.frame ?? .zero, want = NSRectFromString(record.frame)
                let same = abs(frame.minX - want.minX) < 2 && abs(frame.minY - want.minY) < 2
                    && abs(frame.width - want.width) < 2 && abs(frame.height - want.height) < 2
                check(same, "window \(index + 1): its frame (\(NSStringFromRect(want)) → \(NSStringFromRect(frame)))")
                check(controller.window.map(Self.onScreen) == true && controller.window?.isVisible == true, "window \(index + 1): visible on screen")
                let listed = await until(3) { controller.window.map(Self.windowMenuLists) == true }
                check(listed, "window \(index + 1): in the Window menu (\(controller.window?.title.debugDescription ?? "-"), menu \(Self.windowMenuTitles))")
            }
            stillInBackground("the relaunch")
            await linkFromAnotherApp(normal)
            await settingsAfterRelaunch()
            await holdToQuit()
        }

        /// A link opened in another app (Mail, Finder): LaunchServices sends a GURL
        /// Apple event. It opens in the frontmost window and asks to come to the front.
        func linkFromAnotherApp(_ windows: [BrowserWindowController]) async {
            section("link from another app")
            guard windows.count >= 2, let first = windows.first, let last = windows.last else { return }
            // The user last used the first window (z-order), the other was made later.
            first.window?.orderFront(nil)
            await runner.sleep(0.2)
            let front = app.frontmostBrowser
            check(front === first, "the frontmost window is the one ordered front")
            let requests = RealLaunchProbe.activationRequests
            let url = "https://example.com/kite-real-launch"
            Self.sendGetURL(url)
            let landed = await until(3) { windows.contains { $0.model.allTabs.contains { $0.url?.absoluteString == url } } }
            let owner = windows.first { $0.model.allTabs.contains { $0.url?.absoluteString == url } }
            check(landed, "the link opens in a tab")
            check(owner === first, "…in the frontmost window, not the newest (\(owner === last ? "went to the newest" : "ok"))")
            check(owner?.model.selectedTab?.url?.absoluteString == url, "…selected")
            check(RealLaunchProbe.activationRequests > requests, "…and Kite asks to come to the front (recorded)")
            if let owner, let tab = owner.model.allTabs.first(where: { $0.url?.absoluteString == url }) { owner.model.close(tab) }
            // A file opened with Kite (Finder ▸ Open With): application(_:open:).
            if let dir = dataDir {
                let file = dir.appendingPathComponent("opened.html")
                try? Data("<title>opened</title><p>opened".utf8).write(to: file)
                app.application(NSApp, open: [file])
                check(await until(3) { windows.contains { $0.model.selectedTab?.url?.lastPathComponent == "opened.html" } }, "a file opened with Kite opens in a tab")
            }
            stillInBackground("opening links")
        }

        static func sendGetURL(_ url: String) {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string: url), forKeyword: keyDirectObject)
            var reply = AEDesc()
            guard let desc = event.aeDesc else { return }
            // Through the event manager, so the handler Kite registered at launch is what runs.
            let refCon = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
            defer { refCon.deallocate() }
            _ = withUnsafeMutablePointer(to: &reply) { NSAppleEventManager.shared().dispatchRawAppleEvent(desc, withRawReply: $0, handlerRefCon: refCon) }
            AEDisposeDesc(&reply)
        }

        func settingsAfterRelaunch() async {
            section("settings")
            guard let controller = app.frontmostBrowser, let window = controller.window else { return }
            let tabs = controller.model.allTabs.count
            await runner.press(ShortcutSelfTest.Runner.key(","), in: window)
            let opened = await until(3) { Settings.isSettings(controller.model.selectedTab?.url) && controller.model.allTabs.count == tabs + 1 }
            let where_ = app.windows.firstIndex { $0.model.allTabs.contains { Settings.isSettings($0.url) } }.map { "window \($0 + 1) of \(app.windows.count)" } ?? "nowhere"
            check(opened, "⌘, opens Settings as a tab in a restored window (\(where_), selected \(controller.model.selectedTab?.url?.absoluteString ?? "-"), \(tabs) → \(controller.model.allTabs.count) tabs)")
        }

        /// Brave and Arc: Warn Before Quitting on, a quick ⌘Q only warns.
        func holdToQuit() async {
            section("quit")
            guard let window = app.frontmostBrowser?.window else { return }
            QuitConfirmation.isEnabled = true
            runner.terminated = 0
            let notices = RealLaunchProbe.quitNoticeRequests
            await runner.press(ShortcutSelfTest.Runner.key("q"), in: window, settle: 0.2)
            check(QuitConfirmation.shared.isArmed && runner.terminated == 0, "Warn Before Quitting: ⌘Q shows the notice, doesn't quit")
            check(RealLaunchProbe.quitNoticeRequests == notices + 1 || background, "…the Hold ⌘Q notice is shown (recorded)")
            await runner.sleep(QuitConfirmation.holdDuration + QuitConfirmation.lingerDuration + 0.3)
            check(!QuitConfirmation.shared.isArmed && runner.terminated == 0, "…and goes away without quitting")
        }

        // MARK: Cold launch with a URL

        func urlLaunch() async {
            section("url")
            let url = LaunchArguments.string("KiteRealLaunchURL") ?? "https://example.com/"
            let landed = await until(8) { app.windows.contains { $0.model.allTabs.contains { $0.url?.absoluteString == url } } }
            check(landed, "the URL opens (\(url))")
            check(app.windows.count == 1, "in one window (\(app.windows.count))")
            if let controller = app.windows.first {
                let others = controller.model.allTabs.filter { $0.url?.absoluteString != url }
                check(others.isEmpty, "without an extra empty tab (\(controller.model.allTabs.map { $0.url?.absoluteString ?? "new tab" }))")
                check(controller.model.selectedTab?.url?.absoluteString == url, "selected")
            }
            check(RealLaunchProbe.activationRequests > 0, "Kite asks to come to the front (recorded)")
        }

        // MARK: Quit

        /// Prints the summary, then ⌘Q quits the real way (NSApp.terminate, the session is
        /// saved); twice in Brave and Arc with Warn Before Quitting on. The script checks
        /// the process exits.
        func quitForReal() async {
            section("⌘Q")
            if !menuInstalled { check(false, "no menu: ⌘Q can't quit") }
            runner.focusLabel = ""
            print("REAL LAUNCH \(phase) \(preset.rawValue) \(background ? "background" : "normal"): \(runner.passed) passed, \(runner.failed) failed, \(skipped.count) skipped")
            fflush(stdout)
            QuitConfirmation.shared.terminate = { NSApp.terminate(nil) }
            let window = app.frontmostBrowser?.window ?? app.windows.first?.window
            let warn = phase != "url"
            QuitConfirmation.isEnabled = warn
            await runner.press(ShortcutSelfTest.Runner.key("q"), in: window, settle: 0.2)
            if warn { await runner.press(ShortcutSelfTest.Runner.key("q"), in: window, settle: 0.2) }
            await runner.sleep(5)
            print("  FAIL ⌘Q did not quit")
            fflush(stdout)
            exit(2)
        }
    }
}
#endif
