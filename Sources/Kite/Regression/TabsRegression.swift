#if DEBUG
import AppKit
import WebKit

/// Regression tests: tabs, sidebar, groups, split view, settings (see Regression.swift).
@MainActor
enum TabsRegression {
    static let group = RegressionGroup(name: "tabs", cases: links + horizontal + vertical + splits + sleeping + settings)

    private static let links: [RegressionCase] = [
        RegressionCase("0171981a link-new-tab", "A page opened by a link in a new tab stayed hidden behind the New Tab view") { t in
            let port = await t.pages("<!doctype html><title>p</title><a id=a href='/next' target=_blank>next</a>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            _ = await t.js(tab, "document.getElementById('a').click()")
            let opened = await t.until { window.model.selectedTab !== tab && window.model.selectedTab?.committedURL?.path == "/next" }
            guard t.check(opened, "the link opens a tab"), let next = window.model.selectedTab else { return }
            let shown = await t.until(2) { window.webContainer.pageView === next.webView && !window.webContainer.isCovered }
            t.check(shown, "its page is on screen")
        },
        RegressionCase("63761a26 mailto-new-tab", "A mailto: link that opens in a new tab left an empty tab behind", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>p</title><a id=a href='mailto:someone@example.com' target=_blank>write</a>")
            let window = t.window()
            var asked: [URL] = []
            ExternalAppPrompt.testHook = { url, _ in asked.append(url) }
            t.afterwards { ExternalAppPrompt.testHook = nil }
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            for (way, script) in [("a link", "document.getElementById('a').click()"), ("a script's window", "window.open('mailto:someone@example.com'); 0")] {
                asked = []
                _ = await t.js(tab, script)
                t.check(await t.until(3) { !asked.isEmpty }, "\(way): Kite asks about the other app")
                await t.sleep(0.2)
                t.equal(asked.compactMap(\.scheme), ["mailto"], "\(way): asked once")
                t.check(window.model.allTabs == [tab] && window.model.selectedTab === tab, "\(way): no tab was opened", "\(window.model.allTabs.count) tabs")
            }
        },
        // Two more off-screen Kites: the user's, and a test copy told where that one is. The copy runs this case
        // itself (it has `-KiteLinkTargetDir`): it is handed a link, as macOS does.
        RegressionCase("343e8a6b link-to-user", "A link opened in another app vanished into a hidden test copy of Kite", engine: .webkit, timeout: 90) { t in
            if LaunchArguments.string("KiteLinkTargetDir") != nil {
                let launched = Profiles.launchUptime
                Profiles.launchUptime = 0   // links in the first seconds are the copy's own
                t.afterwards { Profiles.launchUptime = launched }
                let port = await t.pages("<title>linked</title>")
                let window = t.window(), before = t.app.windows.map { $0.model.allTabs.count }
                t.app.application(NSApp, open: [URL(string: "http://127.0.0.1:\(port)/linked")!])
                await t.sleep(0.5)
                t.equal(t.app.windows.map { $0.model.allTabs.count }, before, "no tab opens in the hidden copy")
                _ = window
                return
            }
            let user = t.folder(), userLog = t.folder().appendingPathComponent("log"), copyLog = t.folder().appendingPathComponent("log")
            guard t.launchKite(in: user, log: userLog) != nil else { return }
            guard t.check(await t.until(30) { FileManager.default.fileExists(atPath: user.appendingPathComponent("Support/.kite-pid").path) }, "the user's Kite is up") else { return }
            await t.sleep(1)
            guard let copy = t.launchKite(in: t.folder(), log: copyLog, ["-KiteLinkTargetDir", user.path, "-KiteRegressionSelfTest", "tabs",
                                                                       "-KiteRegressionCase", "343e8a6b"]) else { return }
            t.check(await t.until(40) { !copy.isRunning }, "the copy handles the link")
            let text = (try? String(contentsOf: copyLog, encoding: .utf8)) ?? ""
            t.check(text.contains("SELFTEST: 1 passed, 0 failed"), "it keeps nothing for itself", text.split(separator: "\n").last { $0.contains("FAIL") }.map(String.init) ?? "")
            let arrived = await t.until(5) { (try? String(contentsOf: userLog, encoding: .utf8))?.contains("external link http://127.0.0.1") == true }
            t.check(arrived, "the user's Kite gets it")
        },
    ]
}

// MARK: - Helpers

extension RegressionTest {
    /// A window in the Vertical layout (the layout is the app's: switched back afterwards).
    func vertical(_ model: BrowserModel? = nil) -> (window: BrowserWindowController, chrome: ArcChrome)? {
        use(.arc)
        let window = model.map(open) ?? self.window()
        guard let chrome = window.chrome as? ArcChrome else { check(false, "the Vertical layout"); return nil }
        chrome.setSidebarHidden(false, animated: false)
        return (window, chrome)
    }

    func horizontal() -> (window: BrowserWindowController, chrome: BraveChrome)? {
        use(.brave)
        let window = self.window()
        guard let chrome = window.chrome as? BraveChrome else { check(false, "the Horizontal layout"); return nil }
        return (window, chrome)
    }

    /// Switches the layout for this case.
    func use(_ interface: Interface) {
        let before = Preferences.shared.interface
        guard before != interface else { return }
        Preferences.shared.interface = interface
        afterwards { Preferences.shared.interface = before }
    }

    /// A window on a model made beforehand.
    func open(_ model: BrowserModel) -> BrowserWindowController {
        let controller = app.openWindow(model: model)
        afterwards { controller.window?.close() }
        return controller
    }

    func layout(_ window: BrowserWindowController) {
        window.window?.contentView?.layoutSubtreeIfNeeded()
        (window.chrome as? ArcChrome)?.sidebar.currentSpace?.layoutRows(animated: false)
    }

    /// Tabs with a title and no page loaded (an address nothing answers at).
    func sleepers(_ titles: [String], in window: BrowserWindowController) -> [Tab] {
        titles.map { title in
            let tab = Tab(url: URL(string: "http://127.0.0.1:1/\(title.lowercased())"), title: title)
            window.model.insert(tab, select: false)
            return tab
        }
    }

    func item(_ title: String, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.title == title { return item }
            if let sub = item.submenu, let found = self.item(title, in: sub) { return found }
        }
        return nil
    }

    /// Chooses a menu item, as AppKit does.
    @discardableResult
    func choose(_ title: String, in menu: NSMenu) -> Bool {
        guard let item = item(title, in: menu), let action = item.action else { return check(false, "menu item “\(title)”") }
        return NSApp.sendAction(action, to: item.target, from: item)
    }

    /// Another off-screen, muted Kite with its data in `folder`; ended with the case.
    func launchKite(in folder: URL, log: URL, _ arguments: [String] = []) -> Process? {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let output = try? FileHandle(forWritingTo: log), let executable = Bundle.main.executableURL else { check(false, "log file"); return nil }
        let kite = Process()
        kite.executableURL = executable
        kite.arguments = ["-KiteBackground", "YES", "-KiteDataDir", folder.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                          "-KitePasswordStore", "memory", "-KiteMuteAll", "YES"] + arguments
        kite.standardOutput = output
        kite.standardError = output
        guard check((try? kite.run()) != nil, "another Kite starts") else { return nil }
        afterwards { if kite.isRunning { kite.terminate(); kite.waitUntilExit() } }
        return kite
    }

    /// Writes a stored property nothing sets from outside (a time that can't be waited for).
    @discardableResult
    func write<T: BitwiseCopyable>(_ value: T, to name: String, of object: AnyObject) -> Bool {
        guard let variable = class_getInstanceVariable(type(of: object), name) else { return check(false, "stored property \(name)") }
        let place = Unmanaged.passUnretained(object).toOpaque() + ivar_getOffset(variable)
        place.storeBytes(of: value, as: T.self)
        return true
    }

    func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }

    /// An icon of one color, as the store keeps it.
    func icon(_ color: NSColor) -> Data {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        color.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 32).fill(using: .copy)
        NSGraphicsContext.restoreGraphicsState()
        return image.representation(using: .png, properties: [:])!
    }

    func firstPixel(_ image: CGImage?) -> [UInt8] {
        image.flatMap(FaviconStore.rawPixels(of:)).map { Array($0.prefix(4)) } ?? []
    }
}
#endif
