#if DEBUG
import AppKit
import WebKit

/// Regression tests: full screen, keyboard focus, windows (see Regression.swift).
@MainActor
enum WindowRegression {
    static let group = RegressionGroup(name: "window", cases: windows + focus + fullscreen + december28)

    static let windows: [RegressionCase] = [
        RegressionCase("078a4729 lone-tab-full-screen", "Dragging the only tab of a full-screen window moved that window") { t in
            t.use(.brave)
            let window = t.window()
            let tab = window.model.newTab(url: URL(string: "about:blank"))
            for other in window.model.allTabs where other !== tab { window.model.close(other) }
            guard let strip = (window.chrome as? BraveChrome)?.strip else { t.check(false, "tab strip"); return }
            let edge = t.cover(window)
            let frame = window.browserWindow.frame, count = t.app.windows.count
            t.check(window.browserWindow.isFullScreenPresentation, "the window is in full screen")
            for whole in [false, true] {
                var payload = TabDragSession.Payload.tab(tab)
                if whole {
                    payload = .group(window.model.createGroup(with: [tab]).id)
                }
                TabDragSession.trace = []
                TabDragSession.tearOff(payload, from: strip, grab: 20, at: NSPoint(x: frame.midX, y: frame.midY - 200))
                let what = whole ? "group" : "tab"
                t.check(!TabDragSession.trace.contains("release window"), "no window follows the \(what)", TabDragSession.trace.joined(separator: ", "))
                t.equal(window.browserWindow.frame, frame, "the \(what)'s window stays put")
                t.equal(t.app.windows.count, count, "no window is added for the \(what)")
            }
            edge.finish()
        },
        RegressionCase("2a24572e hidden-window-distance", "Hidden windows slid through the picture while the user switched Spaces") { t in
            let screens = NSScreen.screens.map(\.frame)
            let right = screens.map(\.maxX).max() ?? 0, widest = screens.map(\.width).max() ?? 0
            let window = t.window().browserWindow
            t.check(window.frame.minX >= right + 4 * widest, "a hidden window is display widths away", "\(window.frame) beside \(right)")
            window.setFrame(NSRect(x: 100, y: 100, width: 900, height: 600), display: false)
            t.check(window.frame.minX >= right + 4 * widest, "also after it is moved onto a display", "\(window.frame)")
        },
        // A side Kite only passes links on when it was started with -KiteLinkTargetDir: the case starts "the user's Kite",
        // then itself again in a second Kite that has that argument, where the link arrives.
        RegressionCase("343e8a6b link-to-user-kite", "A link from another app vanished in an invisible test Kite", engine: .webkit, timeout: 60) { t in
            let link = URL(string: "http://127.0.0.1:9/sign-in")!
            if LaunchArguments.string("KiteLinkTargetDir") != nil {
                let started = Profiles.launchUptime
                Profiles.launchUptime = started - 60   // past the seconds in which a link belongs to this Kite
                t.afterwards { Profiles.launchUptime = started }
                _ = t.window()
                t.app.application(NSApp, open: [link])
                t.check(!t.app.windows.contains { $0.model.allTabs.contains { $0.url == link } }, "the invisible Kite doesn't keep the link")
                return
            }
            let users = SideKite(t.folder(), []), folder = users.folder
            t.afterwards { users.stop() }
            let pid = folder.appendingPathComponent("Support/.kite-pid")
            guard t.check(await t.until(25) { FileManager.default.fileExists(atPath: pid.path) }, "the user's Kite is up") else { return }
            await t.sleep(0.5)
            let side = SideKite(t.folder(), ["-KiteLinkTargetDir", folder.path, "-KiteRegressionSelfTest", "window", "-KiteRegressionCase", "343e8a6b"])
            t.afterwards { side.stop() }
            t.check(await t.until(25) { !side.process.isRunning } && side.process.terminationStatus == 0, "the invisible Kite passes the link on", side.text)
            t.check(await t.until(8) { users.text.contains("external link \(link.absoluteString)") }, "the user's Kite opens it")
        },
        RegressionCase("63761a26 layout-switch-closed-window", "Switching layout just after closing a window rebuilt that window") { t in
            let window = t.window()
            let tab = window.model.newTab(url: URL(string: "about:blank"))
            window.window?.close()
            let chrome = window.chrome
            t.check(tab.webView == nil, "the closed tab has no web view")
            t.use(Preferences.shared.interface == .arc ? .brave : .arc)
            t.check(window.chrome === chrome, "the closed window keeps its old interface")
            t.check(window.model.allTabs.allSatisfy { $0.webView == nil }, "no web view is made for its tabs")
        },
        RegressionCase("6d1d1d77 restored-window-without-tab", "A restored Horizontal window opened without any tab") { t in
            t.use(.brave)
            let page = TabRecord(id: UUID(), kind: .normal, url: URL(string: "about:blank"), homeURL: nil, title: "Elsewhere", state: nil, lastActive: nil)
            @MainActor func space(_ name: String, _ tabs: [TabRecord]) -> SpaceRecord {
                SpaceRecord(id: UUID(), name: name, icon: "circle", theme: .default, pinned: [], tabs: tabs, selected: nil)
            }
            let before = t.app.windows.map(ObjectIdentifier.init)
            t.app.restore([WindowRecord(favorites: [], spaces: [space("Empty", []), space("Other", [page])], currentSpace: 0, frame: nil)])
            guard let window = t.app.windows.first(where: { !before.contains(ObjectIdentifier($0)) }) else { t.check(false, "a window is restored"); return }
            t.afterwards { window.window?.close() }
            t.check(!window.model.stripTabs.isEmpty, "the tab strip has a tab")
            t.check(window.model.selectedTab != nil, "a tab is selected")
        },
        RegressionCase("7c7b98da link-brings-window-forward", "A link clicked in another app opened behind that app or in a minimized window") { t in
            // What a link from another app ends in: out of the Dock, in front, and Kite asks to become active (refused in a background run).
            let minimized = MinimizedWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: true)
            minimized.isReleasedWhenClosed = false
            let refused = KiteApplication.droppedActivations
            NSApp.kiteBringForward(minimized)
            t.equal(minimized.log, ["deminiaturize", "front"], "a minimized window comes out of the Dock and to the front")
            t.check(KiteApplication.droppedActivations > refused, "Kite asks to become the active app")
        },
        RegressionCase("b5d84686 hidden-buttons-title-change", "Hidden window buttons came back when the title changed") { t in
            t.use(.arc)
            let hidden = Preferences.shared.arcSidebarHidden
            t.afterwards { Preferences.shared.arcSidebarHidden = hidden }
            let window = t.window()
            _ = window.model.newTab(url: URL(string: "about:blank"))
            guard let arc = window.chrome as? ArcChrome else { t.check(false, "Vertical layout"); return }
            arc.setSidebarHidden(true, animated: false)
            window.window?.contentView?.layoutSubtreeIfNeeded()
            let buttons = t.windowButtons(window)
            t.check(buttons.count == 3 && buttons.allSatisfy(\.isHidden), "the buttons go with the sidebar")
            // AppKit shows them again when it re-tiles the title bar for the pointer (not in a background run: done by hand).
            buttons.forEach { $0.isHidden = false }
            t.retitle(window)
            t.check(buttons.allSatisfy(\.isHidden), "they stay hidden after the title bar is laid out again")
        },
        RegressionCase("b5d84686 buttons-stay-in-place", "The window buttons jumped into the top left corner") { t in
            for layout in [Interface.brave, .arc] {
                t.use(layout)
                let window = t.window()
                _ = window.model.newTab(url: URL(string: "about:blank"))
                window.window?.contentView?.layoutSubtreeIfNeeded()
                let buttons = t.windowButtons(window)
                @MainActor func places() -> [NSPoint] { buttons.map { $0.convert($0.bounds, to: nil).origin } }
                let before = places()
                guard let x = window.browserWindow.trafficLightsX, let height = window.browserWindow.titlebarHeight, buttons.count == 3 else {
                    t.check(false, "\(layout.title) places its buttons"); continue
                }
                t.retitle(window)
                let after = places()
                t.equal(after, before, "\(layout.title): the buttons stay where they were")
                for (index, button) in buttons.enumerated() {
                    t.check(abs(after[index].x - x.first - CGFloat(index) * x.pitch) < 1, "\(layout.title): button \(index) at the layout's place", "\(after[index].x)")
                    let fromTop = window.browserWindow.frame.height - after[index].y - button.bounds.height / 2
                    t.check(abs(fromTop - height / 2) < 2, "\(layout.title): button \(index) centered in the layout's top row", "\(fromTop) of \(height)")
                }
            }
        },
        RegressionCase("d12373ff agent-prompt-stays-back", "An agent's prompt brought Kite to the front and took the keyboard") { t in
            let window = t.window()
            let tab = window.model.newTab(url: URL(string: "about:blank"))
            AgentHeadless.place(window)
            t.equal(KiteApplication.agentPresentations, 0, "no agent prompt is up")
            var answer: Bool?
            let dialog = AgentDialog(kind: .confirm, message: "Go on?", defaultText: nil, host: "example.test", tab: tab) { ok, _ in answer = ok }
            dialog.present(in: window.window)
            let sheet = window.window?.attachedSheet
            t.check(sheet != nil && sheet?.isVisible == false && NSApp.modalWindow == nil, "the prompt is held, not shown")
            let refused = KiteApplication.droppedActivations
            t.equal(KiteApplication.agentPresentations, 1, "it counts as an agent's, which may not take the keyboard")
            NSApp.kiteBringForward(nil)
            t.check(KiteApplication.droppedActivations > refused, "Kite's activation is refused")
            t.check(!NSApp.isActive, "Kite is not the active app")
            dialog.answer(accept: true, text: nil)
            t.check(await t.until(2) { answer == true && KiteApplication.agentPresentations == 0 }, "the held prompt still answers")
            t.check(window.window?.attachedSheet == nil, "and is gone")
        },
        RegressionCase("e5db82a3 macos-look", "Kite was drawn in macOS's old compatibility look") { t in
            // MH_EXECUTE image 0: LC_BUILD_VERSION's SDK decides the look; SwiftPM writes the deployment target there.
            guard let versions = builtVersions() else { t.check(false, "the binary has a build version"); return }
            t.check(versions.sdk >= 26, "built against the macOS 26 SDK or later", "SDK \(versions.sdk), minimum \(versions.minimum)")
        },
    ]

    /// The main binary's minimum macOS and SDK (major versions).
    private static func builtVersions() -> (minimum: UInt32, sdk: UInt32)? {
        for image in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(image), header.pointee.filetype == UInt32(MH_EXECUTE) else { continue }
            var at = UnsafeRawPointer(header) + MemoryLayout<mach_header_64>.size
            for _ in 0..<header.pointee.ncmds {
                let command = at.load(as: load_command.self)
                if command.cmd == UInt32(LC_BUILD_VERSION) {
                    let version = at.load(as: build_version_command.self)
                    return (version.minos >> 16, version.sdk >> 16)
                }
                at += Int(command.cmdsize)
            }
        }
        return nil
    }
}

/// Another invisible Kite of this build, with a profile of its own.
private final class SideKite: @unchecked Sendable {
    let folder: URL
    let process = Process()
    private let output = Pipe()
    private let lock = NSLock()
    private var data = Data()

    init(_ folder: URL, _ arguments: [String]) {
        self.folder = folder
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["-KiteBackground", "YES", "-KiteDataDir", folder.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                             "-KitePasswordStore", "memory", "-KiteMuteAll", "YES"] + arguments
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] file in
            let more = file.availableData
            guard let self else { return }
            self.lock.withLock { self.data.append(more) }
        }
        try? process.run()
    }

    /// What it has written so far.
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }

    func stop() {
        output.fileHandleForReading.readabilityHandler = nil
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }
}

/// Says it is in the Dock; notes what is asked of it and never goes on screen.
private final class MinimizedWindow: NSWindow {
    var log: [String] = []
    override var isMiniaturized: Bool { !log.contains("deminiaturize") }
    override func deminiaturize(_ sender: Any?) { log.append("deminiaturize") }
    override func makeKeyAndOrderFront(_ sender: Any?) { log.append("front") }
}

extension RegressionTest {
    /// The window in edge-to-edge full screen, off screen and without a Space.
    func cover(_ controller: BrowserWindowController, size: NSSize = NSSize(width: 1512, height: 982)) -> EdgeFullScreen {
        let window = controller.browserWindow
        let session = EdgeFullScreen(window)
        window.edgeFullScreen = session
        session.cover(NSRect(origin: window.frame.origin, size: size))
        window.contentView?.layoutSubtreeIfNeeded()
        afterwards { if window.edgeFullScreen === session { session.finish() } }
        return session
    }

    func windowButtons(_ controller: BrowserWindowController) -> [NSButton] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { controller.window?.standardWindowButton($0) }
    }

    /// A new title, and AppKit laying out its title bar again (as on hovering the green button).
    func retitle(_ controller: BrowserWindowController) {
        guard let window = controller.window, let frame = window.contentView?.superview else { return }
        window.title = "Another title \(UUID().uuidString)"
        frame.needsLayout = true
        frame.layoutSubtreeIfNeeded()
        let place = NSSelectorFromString("_updateButtonPositions")
        if frame.responds(to: place) { frame.perform(place) }
    }

    /// Every view of a type below `root`.
    func views<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    /// Runs `body` in the page as the user's doing (it may ask for full screen); the result as text.
    @discardableResult
    func run(_ page: WKWebView, _ body: String) async -> String {
        do { return "\(try await page.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
        catch { return "error: \(error.localizedDescription)" }
    }

    /// Presses keys the way ShortcutSelfTest does; the window that stands in for the key window is forgotten afterwards.
    func keyboard() -> ShortcutSelfTest.Runner {
        afterwards { (NSApp as? KiteApplication)?.testKeyWindow = nil }
        return ShortcutSelfTest.Runner(app)
    }
}
#endif
