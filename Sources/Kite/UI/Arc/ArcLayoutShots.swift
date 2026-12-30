#if DEBUG
import AppKit

/// Debug-only captures of the Vertical layout's window states, for design review: the window as it
/// opens (no tab, the command bar up), the sidebar on either side, the hidden sidebar slid in, and
/// tab groups open and collapsed, in light and dark. Captured from the window server (the window
/// stays off screen) and saved as PNGs, then the app quits:
///
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -interface arc \
///        -KiteArcLayoutShots <folder> [-KiteArcLayoutScenes launch,empty,sides,groups]
@MainActor
enum ArcLayoutShots {
    private static var started = false

    static func runIfRequested(_ chrome: ArcChrome) {
        guard AppDelegate.isBackground, let folder = LaunchArguments.string("KiteArcLayoutShots"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        let scenes = Set((LaunchArguments.string("KiteArcLayoutScenes") ?? "launch,empty,sides,groups").split(separator: ",").map(String.init))
        let runner = Runner(chrome, folder: URL(fileURLWithPath: folder))
        Task { @MainActor in
            await runner.run(scenes)
            print("ARC LAYOUT SHOTS: \(runner.saved) saved")
            fflush(stdout)
            exit(0)
        }
    }

    @MainActor final class Runner {
        private let first: ArcChrome
        let controller: BrowserWindowController
        /// The window's Vertical chrome now (an interface switch makes a new one).
        var c: ArcChrome { (controller.chrome as? ArcChrome) ?? first }
        let folder: URL
        var saved = 0
        var m: BrowserModel { c.model }

        init(_ chrome: ArcChrome, folder: URL) {
            first = chrome
            controller = chrome.controller
            self.folder = folder
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        /// The whole window, or `crop` (window points, top left origin) of it.
        func shot(_ name: String, crop: NSRect? = nil) async {
            await sleep(0.35)
            guard let window = c.root.window, let frame = ArcGlassSelfTest.Frame.capture(window) else { return }
            var image = frame.image
            if let crop {
                let s = frame.scale
                image = image.cropping(to: CGRect(x: crop.minX * s, y: crop.minY * s, width: crop.width * s, height: crop.height * s)) ?? image
            }
            let file = folder.appendingPathComponent(name + ".png")
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
            saved += 1
        }

        func appearance(_ dark: Bool) async {
            c.controller.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            await sleep(0.2)
        }

        func size(_ width: CGFloat, _ height: CGFloat) {
            c.controller.window?.setContentSize(NSSize(width: width, height: height))
            c.root.layoutSubtreeIfNeeded()
        }

        func side(_ right: Bool) {
            Preferences.shared.arcSidebarOnRight = right
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            c.root.layoutSubtreeIfNeeded()
        }

        func colorful(_ on: Bool) {
            Preferences.shared.arcSidebarColor = on ? .page : .neutral
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }

        /// No tab in the window, as a new window opens.
        func empty() {
            c.dismissCommandBar(restoreFocus: false)
            for tab in m.currentSpace.tabs { m.close(tab) }
            m.close(m.newTab(url: nil, select: true))
        }

        func page(_ title: String, _ background: String, _ ink: String) -> URL {
            ArcDesignShot.page(title, background: background, ink: ink)
        }

        func run(_ scenes: Set<String>) async {
            await sleep(0.8)
            if scenes.contains("launch") { await shot("launch") }
            if scenes.contains("colorstart") {
                // Launched with the sidebar where it is (on the right for this check) and the colorful sidebar on.
                size(1280, 800)
                empty()
                m.newTab(url: page("Edges", "linear-gradient(90deg,#f4efe6 0 70%,#1d4e89 70%)", "#333"), select: true)
                await sleep(1.5)
                await shot("colorstart")
            }
            if scenes.contains("switch") {
                // The welcome's layout step: Horizontal, then back to Vertical, with no tab in the window.
                Preferences.shared.interface = .brave
                await sleep(0.6)
                Preferences.shared.interface = .arc
                await sleep(0.6)
                c.showCommandBar(.newTab)
                await shot("switch")
                let rows = m.currentSpace.tabs.count
                print("ARC LAYOUT switch: today tabs \(rows) (want 0)")
                print("ARC LAYOUT switch: selected \(m.selectedTab.map { "\($0.url?.absoluteString ?? "nil") webView \($0.webView != nil)" } ?? "none"), tabs \(m.allTabs.count)")
            }
            for dark in [false, true] {
                let look = dark ? "dark" : "light"
                await appearance(dark)
                if scenes.contains("empty") {
                    for right in [false, true] {
                        side(right)
                        for (w, h) in [(CGFloat(1280), CGFloat(800)), (760, 560)] {
                            size(w, h)
                            empty()
                            c.showCommandBar(.newTab)
                            await shot("empty-\(look)-\(Int(w))-\(right ? "right" : "left")-bar")
                            c.dismissCommandBar(restoreFocus: false)
                            await shot("empty-\(look)-\(Int(w))-\(right ? "right" : "left")")
                        }
                    }
                    side(false)
                }
                if scenes.contains("sides") {
                    size(1280, 800)
                    empty()
                    m.newTab(url: page("Field notes", "#ffffff", "#333"), select: false)
                    m.newTab(url: page("Night desk", "#101820", "#d8dde3"), select: false)
                    m.newTab(url: page("Field notes", "#ffffff", "#333"), select: true)
                    for right in [false, true] {
                        side(right)
                        await shot("sides-\(look)-\(right ? "right" : "left")")
                        c.setSidebarHidden(true, animated: false)
                        c.root.layoutSubtreeIfNeeded()
                        c.showOverlay()
                        await sleep(0.4)
                        await shot("sides-\(look)-\(right ? "right" : "left")-revealed")
                        c.setSidebarHidden(false, animated: false)
                        c.root.layoutSubtreeIfNeeded()
                    }
                    // The colorful sidebar mirrors the page edge beside it: a page with a colored right edge.
                    let edged = m.newTab(url: page("Edges", "linear-gradient(90deg,#f4efe6 0 70%,#1d4e89 70%)", "#333"), select: true)
                    colorful(true)
                    for right in [false, true] {
                        side(right)
                        await sleep(1.0)
                        await shot("sides-\(look)-\(right ? "right" : "left")-colorful")
                        c.setSidebarHidden(true, animated: false)
                        c.root.layoutSubtreeIfNeeded()
                        c.showOverlay()
                        await sleep(0.5)
                        await shot("sides-\(look)-\(right ? "right" : "left")-colorful-revealed")
                        c.setSidebarHidden(false, animated: false)
                        c.root.layoutSubtreeIfNeeded()
                    }
                    colorful(false)
                    m.close(edged)
                    side(false)
                }
                if scenes.contains("fade") {
                    // A list longer than the sidebar: whole at its ends, dissolving under the address bar in between.
                    size(1000, 560)
                    empty()
                    let tabs = (1...18).map { m.newTab(url: dark ? page("Tab \($0)", "#000000", "#d8dde3") : page("Tab \($0)", "#ffffff", "#333"), select: false) }
                    m.currentSpace.tabs = tabs
                    m.structureDidChange()
                    m.createGroup(with: Array(tabs[0...3]), title: "Essentials", color: .blue)
                    for tab in tabs { m.select(tab) }
                    m.select(tabs[8])
                    await sleep(1)
                    colorful(true)
                    await sleep(0.6)
                    guard let space = c.sidebar.currentSpace, let document = space.scrollView.documentView else { return }
                    let end = document.frame.height - space.scrollView.contentView.bounds.height
                    let bar = c.sidebar.frame
                    for (name, y) in [("top", 0), ("start", 12), ("middle", 58), ("group", 112), ("tabs", 152), ("end", end)] {
                        space.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                        space.scrollView.reflectScrolledClipView(space.scrollView.contentView)
                        print("ARC LAYOUT fade \(look) \(name): \(space.fadeStrength), masked \(space.layer?.mask != nil)")
                        await shot("fade-\(look)-\(name)", crop: NSRect(x: 0, y: 0, width: bar.maxX + 40, height: c.root.bounds.height))
                    }
                    colorful(false)
                }
                if scenes.contains("actions") {
                    // Renaming a group in its header, the menu's color row, a tab dragged onto another and onto a split.
                    size(1000, 560)
                    empty()
                    let tabs = ["Inbox", "Pull requests", "Build logs", "Design review", "Weekend trip", "Train times"].map {
                        m.newTab(url: dark ? page($0, "#15171c", "#d8dde3") : page($0, "#ffffff", "#333"), select: false)
                    }
                    m.currentSpace.tabs = tabs
                    m.structureDidChange()
                    let work = m.createGroup(with: Array(tabs[1...2]), title: "Work", color: .blue)
                    for tab in tabs { m.select(tab) }
                    m.select(tabs[0])
                    await sleep(1)
                    let crop = NSRect(x: 0, y: 0, width: c.sidebar.frame.maxX + 40, height: c.root.bounds.height)
                    c.renameGroup(work)
                    await shot("actions-\(look)-rename", crop: crop)
                    c.controller.window?.makeFirstResponder(nil)
                    let row = TabGroupColorRow(selected: .blue, sidebar: true) { _ in }
                    row.wantsLayer = true
                    row.layer?.backgroundColor = NSColor(white: dark ? 0.16 : 0.96, alpha: 1).cgColor
                    row.setFrameOrigin(NSPoint(x: 300, y: 200))
                    c.root.addSubview(row)
                    await shot("actions-\(look)-colors", crop: NSRect(x: 290, y: 190, width: row.frame.width + 20, height: 50))
                    row.removeFromSuperview()
                    func hover(_ tab: Tab, over view: NSView?, _ name: String) async {
                        guard let view, let space = c.sidebar.currentSpace else { return }
                        c.dragBegan(tab)
                        c.root.layoutSubtreeIfNeeded()
                        await sleep(0.4)
                        let at = c.sidebar.convert(NSPoint(x: view.frame.midX, y: view.frame.midY), from: view.superview)
                        c.sidebar.showGap(c.sidebar.dropTarget(at: at, dragging: tab))
                        await shot("actions-\(look)-\(name)", crop: crop)
                        print("ARC LAYOUT \(name): marked \(space.testSplitTarget != nil)")
                        c.sidebar.showGap(nil)
                        c.dragEnded()
                        await sleep(0.4)
                    }
                    await hover(tabs[5], over: c.sidebar.currentSpace?.row(for: tabs[3]), "onto-tab")
                    c.makeSplit(tabs[3], tabs[4])
                    await sleep(0.4)
                    await hover(tabs[5], over: c.sidebar.currentSpace?.splitRow(for: tabs[3]), "onto-split")
                    for split in c.splitGroups { c.endSplit(split) }
                }
                if scenes.contains("groups") {
                    size(1280, 800)
                    empty()
                    let names = [("Inbox", "#ffffff"), ("Pull requests", "#ffffff"), ("Build logs", "#f4f6fb"), ("Design review", "#ffffff"),
                                 ("Weekend trip", "#ffffff"), ("Train times", "#ffffff"), ("Recipes", "#ffffff"), ("Reading list", "#ffffff"),
                                 ("Notes", "#ffffff")]
                    // Dark: dark pages, so the chrome follows the color mode and not a white page.
                    let tabs = names.map { m.newTab(url: dark ? page($0.0, "#15171c", "#d8dde3") : page($0.0, $0.1, "#333"), select: false) }
                    m.currentSpace.tabs = tabs
                    m.structureDidChange()
                    let work = m.createGroup(with: Array(tabs[1...3]), title: "Work", color: .blue)
                    let trip = m.createGroup(with: Array(tabs[4...5]), title: "Trip", color: .green)
                    m.createGroup(with: Array(tabs[6...7]), color: .orange)
                    for tab in tabs { m.select(tab) }   // loaded, with their titles
                    m.select(tabs[2])
                    await sleep(1.2)
                    for mode in [ArcSidebarColor.neutral, .page, .space] {
                        Preferences.shared.arcSidebarColor = mode
                        NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
                        for right in [false, true] {
                            side(right)
                            await sleep(0.6)
                            let bar = c.sidebar.frame, h = c.root.bounds.height
                            let crop = right ? NSRect(x: bar.minX - 280, y: 0, width: bar.width + 280, height: h)
                                : NSRect(x: 0, y: 0, width: bar.maxX + 280, height: h)
                            let name = "groups-\(look)-\(mode.rawValue)-\(right ? "right" : "left")"
                            await shot(name + "-open", crop: crop)
                            if let header = c.sidebar.currentSpace?.groupHeader(for: work) {
                                header.setHovered(true)
                                await shot(name + "-open-hover", crop: crop)
                                header.setHovered(false)
                            }
                            // Work holds the selected tab: collapsed, its card keeps that tab; Trip is the header alone.
                            m.setCollapsed(trip, true)
                            m.setCollapsed(work, true)
                            await sleep(0.5)
                            await shot(name + "-collapsed", crop: crop)
                            if let header = c.sidebar.currentSpace?.groupHeader(for: trip) {
                                header.setHovered(true)
                                c.groupFlyout.show(for: header)
                                await shot(name + "-flyout", crop: crop)
                                header.setHovered(false)
                                c.groupFlyout.hide()
                            }
                            m.setCollapsed(work, false)
                            m.setCollapsed(trip, false)
                            await sleep(0.4)
                        }
                    }
                    side(false)
                    colorful(false)
                }
            }
        }
    }
}
#endif
