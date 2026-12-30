#if DEBUG
import AppKit

/// Debug-only checks of spaces (create, switch with wrap-around, delete with Undo, colors and
/// their contrast, session round trips), "Separate favorites for each space" (on, off and on
/// again with nothing lost) and "Show the last used tab after closing a tab". Runs in either
/// layout; the sidebar parts (bottom bar, editor, toast) only in Vertical.
///
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -interface arc \
///        -KiteSpacesSelfTest YES [-KiteSpacesShots <folder>]
///
/// `-KiteSpacesShots` writes PNGs of the sidebar's bottom bar and the space editor, light and dark.
/// Prints "SPACES SELFTEST: n passed, m failed" and quits.
@MainActor
enum SpacesSelfTest {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteSpacesSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            let runner = Runner(controller)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("SPACES SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let controller: BrowserWindowController
        var log: [String] = []
        var passed = 0, failed = 0
        var model: BrowserModel { controller.model }
        var arc: ArcChrome? { controller.chrome as? ArcChrome }
        let prefs = Preferences.shared

        init(_ controller: BrowserWindowController) { self.controller = controller }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func page(_ name: String) -> URL { URL(string: "about:blank#\(name)")! }

        func run() async {
            log.append("Spaces self-test (\(prefs.interface.rawValue))")
            let savedSeparate = prefs.separateFavoritesPerSpace, savedRecent = prefs.selectRecentTabOnClose
            prefs.separateFavoritesPerSpace = false
            model.setSeparatesFavorites(false)
            prefs.selectRecentTabOnClose = true
            palette()
            await spaces()
            separateFavorites()
            recentTabs()
            if arc != nil { await shots() }
            prefs.separateFavoritesPerSpace = savedSeparate
            prefs.selectRecentTabOnClose = savedRecent
        }

        // MARK: Palette

        func resolve(_ color: NSColor, dark: Bool) -> NSColor {
            var out = color
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                out = color.usingColorSpace(.sRGB) ?? color
            }
            return out
        }

        func palette() {
            check(SpaceColor.allCases.count >= 8 && SpaceColor.allCases.count <= 10, "a fixed palette of \(SpaceColor.allCases.count) colors")
            check(SpaceColor.gray.isNeutral && SpaceColor.allCases.filter(\.isNeutral).count == 1, "gray is the one neutral color")
            var worstText: CGFloat = 99, worstIcon: CGFloat = 99, worstTitle: CGFloat = 99
            var names: [String] = []
            for color in SpaceColor.allCases {
                for dark in [false, true] {
                    let ground = color.ground(dark: dark)
                    for ink in [ArcColor.sidebarForeground, ArcColor.muted, ArcColor.pillText] {
                        let c = SpaceColor.contrast(SpaceColor.composite(resolve(ink, dark: dark), over: ground), ground)
                        if c < worstText { worstText = c; names = ["\(color.rawValue) \(dark ? "dark" : "light")"] }
                    }
                    worstTitle = min(worstTitle, SpaceColor.contrast(SpaceColor.composite(resolve(ArcColor.titleSelected, dark: dark), over: ground), ground))
                    worstIcon = min(worstIcon, SpaceColor.contrast(color.ink(dark: dark), ground))
                }
            }
            check(worstText >= 4.5, "muted sidebar text reaches 4.5:1 on every space color, light and dark (worst \(String(format: "%.2f", worstText)), \(names.joined()))")
            check(worstTitle >= 7, "tab titles reach 7:1 on every space color (worst \(String(format: "%.2f", worstTitle)))")
            check(worstIcon >= 3, "every space icon reaches 3:1 on its own ground (worst \(String(format: "%.2f", worstIcon)))")
            let grounds = Set(SpaceColor.allCases.map { $0.ground(dark: false).usingColorSpace(.sRGB)!.description })
            check(grounds.count == SpaceColor.allCases.count, "every color has its own ground")
            check(SpaceColor.next(after: [Space(name: "a", color: .gray), Space(name: "b", color: .blue)]) == .teal,
                  "a new space gets the first color no space has")
        }

        // MARK: Spaces

        func spaces() async {
            let first = model.currentSpace
            let start = model.spaces.count
            model.addSpace(name: "Work", icon: "briefcase.fill", color: .blue)
            let work = model.currentSpace
            check(model.spaces.count == start + 1 && work.name == "Work" && work.color == .blue, "create a space with a color: it comes to the front")
            let w1 = model.newTab(url: page("w1"))
            if let arc {
                arc.root.layoutSubtreeIfNeeded()
                let ground = SpaceColor.blue.ground(dark: arc.palette.isDark)
                check(same(arc.palette.background, ground), "the chrome takes the space's color")
                let tints = arc.sidebar.bottomBar.testSpaceTints
                check(tints.count == model.spaces.count && same(resolve(tints[model.currentSpaceIndex], dark: arc.palette.isDark),
                                                                 SpaceColor.blue.ink(dark: arc.palette.isDark)),
                      "the bottom bar shows the space's icon in its color")
                // Context menu: Color with the fixed palette, the space's own checked.
                let menu = arc.spaceMenu(for: work)
                let colors = menu.items.first { $0.title == "Color" }?.submenu
                check(colors?.items.count == SpaceColor.allCases.count && colors?.items.first { $0.state == .on }?.title == "Blue",
                      "the space menu offers the palette, the current color checked")
                check(menu.items.contains { $0.title == "Rename Space" } && menu.items.contains { $0.title == "Delete Space" }
                      && menu.items.contains { $0.title == "Edit Space…" }, "the space menu renames, edits and deletes")
                if let colors, let index = colors.items.firstIndex(where: { $0.title == "Green" }) {
                    model.undo.settle()   // the turn ends: each action is its own entry
                    colors.performActionForItem(at: index)
                    check(work.color == .green && same(arc.palette.background, SpaceColor.green.ground(dark: arc.palette.isDark)),
                          "picking a color from the menu recolors the window")
                    model.undo.settle()
                    UndoCenter.shared.undo(in: model)
                    check(work.color == .blue, "⌘Z puts the color back")
                }
                // Switch by scrolling over the bar, wrapping around.
                let bar = arc.sidebar.bottomBar
                let index = model.currentSpaceIndex
                bar.switchSpace(by: 1)
                check(model.currentSpaceIndex == (index + 1) % model.spaces.count, "scrolling over the bar goes to the next space, wrapping around")
                bar.switchSpace(by: -1)
                check(model.currentSpace === work, "…and back")
                if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0),
                   let event = NSEvent(cgEvent: wheel) {
                    bar.scrollWheel(with: event)
                    check(model.currentSpaceIndex == (index + 1) % model.spaces.count, "a mouse wheel notch over the bar switches one space")
                    model.selectSpace(at: index)
                }
                // The editor shows the color live, changes nothing until Done.
                let editor = ArcSpaceEditor(chrome: arc, space: work)
                _ = editor.view
                editor.choose(.orange)
                check(same(arc.palette.background, SpaceColor.orange.ground(dark: arc.palette.isDark)) && work.color == .blue,
                      "the editor shows the chosen color on the window before Done")
                editor.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                check(same(arc.palette.background, SpaceColor.blue.ground(dark: arc.palette.isDark)) && work.color == .blue,
                      "Cancel puts the space's own color back")
                let creator = ArcSpaceEditor(chrome: arc, space: nil)
                _ = creator.view
                check(creator.color == SpaceColor.next(after: model.spaces), "a new space starts with an unused color")
                creator.choose(.pink)
                creator.testDone()
                creator.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                check(model.currentSpace.color == .pink && same(arc.palette.background, SpaceColor.pink.ground(dark: arc.palette.isDark)),
                      "Create Space makes it with the chosen color")
                model.removeSpace(at: model.currentSpaceIndex)
                model.select(w1)
            }

            // Session: colors, names, tabs; old and unknown colors read as gray.
            let restored = roundTrip(model)
            check(restored?.spaces.map(\.color) == model.spaces.map(\.color) && restored?.spaces.map(\.name) == model.spaces.map(\.name)
                  && restored?.spaces.first { $0.id == work.id }?.tabs.map(\.id) == work.tabs.map(\.id),
                  "session restore keeps spaces, their colors and tabs")
            var old = model.record
            old.spaces[0].color = nil
            old.spaces[min(1, old.spaces.count - 1)].color = "chartreuse"
            let oldModel = BrowserModel(record: old)
            check(oldModel.spaces[0].color == .gray && oldModel.spaces[min(1, old.spaces.count - 1)].color == .gray,
                  "a session without colors, or with one this build doesn't know, loads as gray")
            for tab in oldModel.allTabs { tab.close() }
            restored.map { for tab in $0.allTabs { tab.close() } }

            // Delete: at once, with Undo in the toast (Vertical) or ⌘Z.
            let count = model.spaces.count
            model.undo.settle()
            if let arc {
                arc.deleteSpace(work)
                check(model.spaces.count == count - 1 && !model.spaces.contains { $0 === work }, "Delete Space deletes at once, no sheet")
                check(arc.sidebar.toastActionTitle == "Undo", "…and offers Undo")
                arc.sidebar.pressToastAction()
            } else {
                model.removeSpace(at: model.spaces.firstIndex { $0 === work }!)
                check(model.spaces.count == count - 1, "Delete Space deletes at once")
                model.undo.settle()
                UndoCenter.shared.undo(in: model)
            }
            let back = model.spaces.first { $0.id == work.id }
            check(back?.color == .blue && back?.tabs.contains { $0.url == page("w1") } == true, "Undo brings the space back with its color and tabs")
            if let index = model.spaces.firstIndex(where: { $0.id == work.id }) { model.removeSpace(at: index) }
            if let index = model.spaces.firstIndex(where: { $0 === first }) { model.selectSpace(at: index) }
        }

        func same(_ a: NSColor, _ b: NSColor) -> Bool {
            guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
            return abs(x.redComponent - y.redComponent) < 0.01 && abs(x.greenComponent - y.greenComponent) < 0.01
                && abs(x.blueComponent - y.blueComponent) < 0.01
        }

        func roundTrip(_ model: BrowserModel) -> BrowserModel? {
            let encoder = PropertyListEncoder()
            guard let data = try? encoder.encode(SessionRecord(windows: [model.record])),
                  let session = try? PropertyListDecoder().decode(SessionRecord.self, from: data), let window = session.windows.first
            else { return nil }
            return BrowserModel(record: window)
        }

        // MARK: Separate favorites

        func urls(_ tabs: [Tab]?) -> [String] { (tabs ?? []).map { ($0.homeURL ?? $0.url)?.fragment ?? "?" } }

        func favorite(_ name: String) -> Tab {
            let tab = model.newTab(url: page(name), select: false)
            model.move(tab, to: .favorites, index: .max)
            return tab
        }

        func separateFavorites() {
            model.archive(model.favorites)
            let a = model.currentSpace
            let f1 = favorite("f1"), f2 = favorite("f2")
            model.addSpace(name: "B", icon: "star.fill", color: .green)
            let b = model.currentSpace
            model.selectSpace(at: model.spaces.firstIndex { $0 === a }!)
            model.select(f1)
            check(urls(model.favorites) == ["f1", "f2"], "off: one favorites row")

            prefs.separateFavoritesPerSpace = true
            model.setSeparatesFavorites(true)
            check(a.ownFavorites?.first === f1 && a.ownFavorites?.count == 2, "on: the space in front keeps the very tabs (pages stay loaded)")
            check(urls(b.ownFavorites) == ["f1", "f2"] && b.ownFavorites?.first !== f1, "on: every other space gets its own copy")
            check(model.selectedTab === f1, "on: the favorite in front stays selected")
            model.selectSpace(at: model.spaces.firstIndex { $0 === b }!)
            let f3 = favorite("f3")
            check(urls(model.favorites) == ["f1", "f2", "f3"] && urls(a.ownFavorites) == ["f1", "f2"], "a favorite added in one space stays in it")
            check(model.spaceIndex(of: f3) == model.currentSpaceIndex && model.tab(id: f3.id) === f3 && model.allTabs.contains { $0 === f3 },
                  "a space's favorite is found in its space")
            model.selectSpace(at: model.spaces.firstIndex { $0 === a }!)
            model.select(f3)
            check(model.currentSpace === b && model.selectedTab === f3, "selecting another space's favorite brings its space forward")
            model.undo.settle()
            let restored = roundTrip(model)
            check(urls(restored?.spaces.first { $0.id == b.id }?.ownFavorites) == ["f1", "f2", "f3"]
                  && urls(restored?.spaces.first { $0.id == a.id }?.ownFavorites) == ["f1", "f2"] && urls(restored?.sharedFavorites) == ["f1", "f2"],
                  "session restore keeps each space's favorites and the shared row")
            restored.map { for tab in $0.allTabs { tab.close() } }

            prefs.separateFavoritesPerSpace = false
            model.setSeparatesFavorites(false)
            check(urls(model.favorites) == ["f1", "f2"], "off again: the shared row as it was")
            check(model.selectedTab?.url?.fragment != "f3", "off again: a favorite no longer shown isn't selected")
            check(urls(b.ownFavorites) == ["f1", "f2", "f3"] && !(b.ownFavorites?.contains { $0.isLive } ?? true), "off again: the space's own row is kept, unloaded")
            check(!model.allTabs.contains { $0 === f3 }, "off again: hidden favorites aren't the window's tabs")
            let saved = roundTrip(model)
            check(urls(saved?.spaces.first { $0.id == b.id }?.ownFavorites) == ["f1", "f2", "f3"], "off: the session still keeps each space's row")
            saved.map { for tab in $0.allTabs { tab.close() } }

            prefs.separateFavoritesPerSpace = true
            model.setSeparatesFavorites(true)
            model.selectSpace(at: model.spaces.firstIndex { $0 === b }!)
            check(urls(model.favorites) == ["f1", "f2", "f3"], "on again: nothing lost, the space's own favorites are back")
            // Undo with separate favorites.
            let f4 = model.newTab(url: page("f4"), select: false)
            model.undo.settle()
            model.move(f4, to: .favorites, index: .max)
            model.undo.settle()
            check(urls(model.favorites) == ["f1", "f2", "f3", "f4"], "a tab dragged to the favorites joins this space's row")
            UndoCenter.shared.undo(in: model)
            check(urls(model.favorites) == ["f1", "f2", "f3"] && model.currentSpace.tabs.contains { $0 === f4 }, "⌘Z undoes adding a favorite to a space")
            model.close(f4)
            // Deleting a space takes its favorites; Undo brings them back.
            let bIndex = model.currentSpaceIndex
            model.undo.settle()
            model.removeSpace(at: bIndex)
            model.undo.settle()
            UndoCenter.shared.undo(in: model)
            check(urls(model.spaces.first { $0.id == b.id }?.ownFavorites) == ["f1", "f2", "f3"], "Undo Delete Space brings its favorites back")

            prefs.separateFavoritesPerSpace = false
            model.setSeparatesFavorites(false)
            if let index = model.spaces.firstIndex(where: { $0.id == b.id }) { model.removeSpace(at: index) }
            model.selectSpace(at: model.spaces.firstIndex { $0 === a } ?? 0)
            model.archive(model.favorites)
            a.ownFavorites = nil
            _ = f2
        }

        // MARK: Recently used tab on close

        func recentTabs() {
            model.addSpace(name: "Recent", icon: "clock", color: .purple)
            let space = model.currentSpace
            let t = (1...5).map { model.newTab(url: page("t\($0)"), select: false) }
            model.select(t[0]); model.select(t[3]); model.select(t[1])
            model.close(t[1])
            check(model.selectedTab === t[3], "closing the tab in front shows the one used before it, not its neighbor")
            model.close(t[3])
            check(model.selectedTab === t[0], "…and the one before that")

            // Never-shown tabs: the neighbor.
            model.addSpace(name: "Fresh", icon: "leaf.fill")
            let n = (1...3).map { model.newTab(url: page("n\($0)"), select: false) }
            let strip = model.stripTabs
            model.select(n[1])
            let position = strip.position(of: n[1])!
            let neighbor = strip.indices.contains(position + 1) ? strip[position + 1] : strip[position - 1]
            model.close(n[1])
            check(model.selectedTab === neighbor, "no tab used before it in this space: the neighbor")

            // Tabs used in another space don't count.
            let a1 = model.newTab(url: page("a1"), select: false), a2 = model.newTab(url: page("a2"), select: false)
            let freshIndex = model.currentSpaceIndex
            model.select(a1)
            model.selectSpace(at: model.spaces.firstIndex { $0 === space }!)
            model.select(t[2])
            model.select(a2)
            check(model.currentSpaceIndex == freshIndex, "selecting a tab brings its space")
            model.close(a2)
            check(model.selectedTab === a1, "a tab used in another space in between is skipped")

            // Setting off: the neighbor again.
            prefs.selectRecentTabOnClose = false
            let m = (1...4).map { model.newTab(url: page("m\($0)"), select: false) }
            model.select(m[0]); model.select(m[2])
            let s2 = model.stripTabs, p2 = s2.position(of: m[2])!
            let expected = s2.indices.contains(p2 + 1) ? s2[p2 + 1] : s2[p2 - 1]
            model.close(m[2])
            check(model.selectedTab === expected, "setting off: the neighbor, as before")
            prefs.selectRecentTabOnClose = true

            // Collapsed groups: a tab hidden in one is skipped while another is left.
            let g = (1...3).map { model.newTab(url: page("g\($0)"), select: false) }
            model.select(g[0]); model.select(g[1]); model.select(g[2])
            let group = model.createGroup(with: [g[1]], title: "Hidden")
            model.setCollapsed(group, true)
            model.select(g[2])
            model.close(g[2])
            check(model.selectedTab === g[0], "a recent tab hidden in a collapsed group is skipped")

            // Clean up.
            for name in ["Fresh", "Recent"] {
                if let index = model.spaces.firstIndex(where: { $0.name == name }) { model.removeSpace(at: index) }
            }
        }

        // MARK: Shots

        func shots() async {
            guard let arc, let folder = LaunchArguments.string("KiteSpacesShots"), let window = controller.window else { return }
            let colors: [(String, String, SpaceColor)] = [("Personal", "person.fill", .gray), ("Work", "briefcase.fill", .blue),
                                                          ("Study", "book.fill", .green), ("Home", "house.fill", .orange),
                                                          ("Games", "gamecontroller.fill", .purple)]
            let original = model.currentSpace
            original.name = colors[0].0; original.icon = colors[0].1; original.color = colors[0].2
            model.updateSpace(original)
            for (name, icon, color) in colors.dropFirst() {
                model.addSpace(name: name, icon: icon, color: color)
                model.newTab(url: page(name.lowercased()))
                model.newTab(url: page(name.lowercased() + "2"))
            }
            model.selectSpace(at: 1)
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                arc.refreshColors()
                await sleep(0.4)
                arc.root.layoutSubtreeIfNeeded()
                let mode = dark ? "dark" : "light"
                render(arc.root, to: "\(folder)/sidebar-\(mode).png", crop: arc.sidebar.frame)
                let bar = arc.sidebar.bottomBar
                render(arc.root, to: "\(folder)/bottombar-\(mode).png", crop: arc.root.convert(bar.bounds, from: bar).insetBy(dx: 0, dy: -8))
                // The editor as the popover shows it, over the window.
                let editor = ArcSpaceEditor(chrome: arc, space: model.currentSpace)
                let host = NSView(frame: NSRect(origin: NSPoint(x: arc.sidebar.frame.maxX + 40, y: 120), size: editor.view.frame.size))
                host.wantsLayer = true
                host.layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.97, alpha: 1)).cgColor
                host.layer?.cornerRadius = 12
                host.appearance = window.appearance
                host.addSubview(editor.view)
                arc.root.addSubview(host)
                editor.choose(.green)
                await sleep(0.3)
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                await sleep(0.2)
                render(arc.root, to: "\(folder)/editor-\(mode).png", crop: host.frame.insetBy(dx: -24, dy: -24))
                editor.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                host.removeFromSuperview()
            }
            window.appearance = nil
        }

        /// The view's layer tree drawn into a PNG (web content is out of process: blank), cropped to `crop` (view coordinates).
        func render(_ view: NSView, to path: String, crop: NSRect) {
            guard let layer = view.layer, let window = view.window else { return }
            view.displayIfNeeded()
            let scale = window.backingScaleFactor, size = view.bounds.size
            guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.scaleBy(x: scale, y: scale)
            if view.isFlipped { context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1) }
            layer.render(in: context)
            guard let image = context.makeImage() else { return }
            let flippedY = view.isFlipped ? crop.minY : size.height - crop.maxY
            let rect = CGRect(x: crop.minX * scale, y: flippedY * scale, width: crop.width * scale, height: crop.height * scale)
                .intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
            guard let cropped = image.cropping(to: rect) else { return }
            try? NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
#endif
