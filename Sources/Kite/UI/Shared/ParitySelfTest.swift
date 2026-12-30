#if DEBUG
import AppKit
import WebKit

/// Debug-only check that every preset can do the same things: for each of the
/// two interfaces (switched live, like View ▸ Interface), the same script runs
/// through the menu-bar actions and controller APIs (never a chrome's own
/// views, so it works for whatever chrome a preset installs) and checks the
/// model and window state.
///
/// Run invisibly (never writes the session file; preferences it changes are put back):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteParitySelfTest YES
/// Prints "PARITY SELFTEST <preset>: n passed, m failed" per preset, then
/// "PARITY SELFTEST: n passed, m failed", and quits.
@MainActor
enum ParitySelfTest {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteParitySelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let runner = Runner(controller)
            runner.run {
                print(runner.log.joined(separator: "\n"))
                for (preset, counts) in runner.perPreset {
                    print("PARITY SELFTEST \(preset): \(counts.passed) passed, \(counts.failed) failed")
                }
                print("PARITY SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(runner.failed == 0 ? 0 : 1) }
            }
        }
    }

    /// `-KiteSharedDemo commandBar|split|peek|switcher` (with `-KiteBackground YES`): opens that
    /// shared overlay after launch so `scripts/test-launch.sh` can screenshot it in any preset.
    static func runDemoIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, let demo = LaunchArguments.string("KiteSharedDemo"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let model = controller.model
            @MainActor func page(_ title: String, _ color: String) -> Tab {
                let tab = model.newTab(url: nil, select: false)
                let html = "<html><head><title>\(title)</title></head><body style='font:32px -apple-system;margin:40px;"
                    + "background:\(color)'><h1>\(title)</h1><p>Shared component demo.</p></body></html>"
                tab.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://\(title.lowercased()).example/")!),
                                                       responseHTML: html)
                return tab
            }
            let first = page("Left", "#f4f7ff"), second = page("Right", "#fff7f0")
            model.select(first)
            switch demo {
            case "split": controller.splits.makeSplit(first, second, focus: second)
            case "peek":
                let preview = Tab(url: nil)
                preview.owner = model
                preview.makeWebView().loadSimulatedRequest(URLRequest(url: URL(string: "https://peek.example/")!),
                                                           responseHTML: "<h1 style='font:32px -apple-system;margin:40px'>Peek</h1>")
                controller.showPeek(preview, opener: first)
            case "switcher":
                model.select(second)
                model.select(first)
                controller.handleSwitcherKey(backward: false)
            default:
                controller.showCommandBar(.newTab)
                controller.commandBarView?.testType("tab")
            }
        }
    }

    @MainActor private final class Runner {
        let controller: BrowserWindowController
        var model: BrowserModel { controller.model }
        let app = NSApp.delegate as! AppDelegate
        var log: [String] = []
        var passed = 0
        var failed = 0
        var perPreset: [(String, (passed: Int, failed: Int))] = []
        private var preset: Interface = .brave
        private var savedDefaults: [String: Any?] = [:]
        private let keys = ["interface", "showBookmarksBar", "braveSidebarPanel", "arcSidebarHidden", "searchSuggestions"]

        init(_ controller: BrowserWindowController) { self.controller = controller }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL [\(preset.rawValue)] \(name)") }
            if let last = perPreset.indices.last {
                if condition { perPreset[last].1.passed += 1 } else { perPreset[last].1.failed += 1 }
            }
        }

        // MARK: Driving

        /// Runs a menu command the way the menu bar does: validate, then send to the
        /// item's target or the window controller (background windows are never
        /// key, so NSApp's responder chain would not reach them).
        @discardableResult
        func menu(_ action: Selector, tag: Int = 0, represented: Any? = nil) -> Bool {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.tag = tag
            item.representedObject = represented
            if let found = Self.find(action, in: NSApp.mainMenu), found.target != nil { item.target = found.target }
            let target: AnyObject? = item.target ?? (controller.responds(to: action) ? controller
                : app.responds(to: action) ? app : nil)
            guard let target else { return false }
            let enabled = (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
            guard enabled else { return false }
            _ = target.perform(action, with: item)
            return true
        }

        func enabled(_ action: Selector) -> Bool {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            if let found = Self.find(action, in: NSApp.mainMenu), let target = found.target as? NSMenuItemValidation {
                return target.validateMenuItem(item)
            }
            return controller.validateMenuItem(item)
        }

        static func find(_ action: Selector, in menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == action { return item }
                if let sub = item.submenu, !(sub is LazyMenu), let found = find(action, in: sub) { return found }
            }
            return nil
        }

        static func allItems(_ menu: NSMenu?) -> [NSMenuItem] {
            (menu?.items ?? []).flatMap { item -> [NSMenuItem] in
                [item] + ((item.submenu as? LazyMenu) == nil ? allItems(item.submenu) : [])
            }
        }

        func makeTab(_ name: String, select: Bool = false) -> Tab {
            model.newTab(url: URL(string: "about:blank#\(name)"), select: select)
        }

        /// Runs `steps` one per main-queue turn (some need a run-loop pass or a page load).
        func run(_ done: @escaping () -> Void) {
            log.append("Parity self-test")
            let defaults = UserDefaults.standard.persistentDomain(forName: IsolatedDefaults.domainName) ?? [:]
            for key in keys { savedDefaults[key] = defaults[key] }
            Preferences.shared.searchSuggestions = false   // no network from the command bar
            var steps: [(String, TimeInterval, () -> Void)] = []
            for preset in Interface.allCases {
                steps.append(("\(preset.rawValue): switch", 0.15, { self.begin(preset) }))
                steps.append(("\(preset.rawValue): menu", 0.05, menuParity))
                steps.append(("\(preset.rawValue): tabs", 0.1, tabs))
                steps.append(("\(preset.rawValue): groups", 0.05, groups))
                steps.append(("\(preset.rawValue): split", 0.1, split))
                steps.append(("\(preset.rawValue): split close", 0.05, splitClose))
                steps.append(("\(preset.rawValue): peek", 0.1, peek))
                steps.append(("\(preset.rawValue): command bar", 0.1, commandBar))
                steps.append(("\(preset.rawValue): recent tabs", 0.05, recentTabs))
                steps.append(("\(preset.rawValue): spaces", 0.1, spaces))
                steps.append(("\(preset.rawValue): panels", 0.1, panels))
                steps.append(("\(preset.rawValue): private window", 0.3, privateWindow))
                steps.append(("\(preset.rawValue): private window closed", 0.1, privateWindowClosed))
                steps.append(("\(preset.rawValue): settings", 0.1, settings))
                steps.append(("\(preset.rawValue): bars", 0.15, bars))
                steps.append(("\(preset.rawValue): reader load", 2.0, readerLoad))
                steps.append(("\(preset.rawValue): reader enter", 1.5, readerEnter))
                steps.append(("\(preset.rawValue): reader check", 0.05, readerCheck))
            }
            var remaining = steps[...]
            func next() {
                guard let (name, delay, step) = remaining.popFirst() else {
                    restoreDefaults()
                    done()
                    return
                }
                log.append("- \(name)")
                FileHandle.standardError.write(Data("PARITY step \(name)\n".utf8))   // shows where a hang is
                step()
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { next() }
            }
            next()
        }

        func restoreDefaults() {
            for (key, value) in savedDefaults {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }

        // MARK: Steps

        func begin(_ preset: Interface) {
            self.preset = preset
            perPreset.append((preset.title, (0, 0)))
            Preferences.shared.interface = preset
            if model.allTabs.isEmpty { _ = makeTab("start", select: true) }
            if model.selectedTab == nil, let first = model.stripTabs.first { model.select(first) }
        }

        func menuParity() {
            let chrome = controller.chrome.map { ObjectIdentifier(type(of: $0)) }
            check(chrome == ObjectIdentifier(BrowserWindowController.chromeType(for: preset)), "\(preset.title) chrome installed")
            // Every menu-bar command has a handler in this preset.
            let items = Self.allItems(NSApp.mainMenu).filter { $0.action != nil && $0.submenu == nil }
            let window = controller.window
            let textActions: Set<String> = ["undo:", "redo:", "cut:", "copy:", "paste:", "pasteAsPlainText:", "selectAll:"]
            let orphans = items.filter { item in
                guard let action = item.action else { return false }
                if textActions.contains(NSStringFromSelector(action)) { return false }
                return !(item.target?.responds(to: action) ?? false) && !controller.responds(to: action)
                    && !(window?.responds(to: action) ?? false) && !app.responds(to: action) && !NSApp.responds(to: action)
            }
            check(orphans.isEmpty, "every menu item has a handler (\(items.count) items; orphans: \(orphans.map(\.title)))")
            // No two items share a shortcut.
            var seen: [String: NSMenuItem] = [:]
            var clashes: [String] = []
            for item in items where !item.keyEquivalent.isEmpty {
                let mods = item.keyEquivalentModifierMask.intersection([.command, .control, .option, .shift]).rawValue
                let key = "\(item.keyEquivalent.lowercased())|\(mods)"
                if let other = seen[key], other.action != item.action { clashes.append("\(other.title) / \(item.title)") }
                seen[key] = item
            }
            check(clashes.isEmpty, "no shortcut conflicts (\(clashes))")
            // The preset's own shortcuts.
            let arc = preset.isSidebarStyle
            let save = Self.find(#selector(FeatureCommands.savePageAs(_:)), in: NSApp.mainMenu)
            let pin = Self.find(#selector(BrowserWindowController.togglePin(_:)), in: NSApp.mainMenu)
            let bookmark = Self.find(#selector(BrowserWindowController.bookmarkPage(_:)), in: NSApp.mainMenu)
            check(save?.keyEquivalent == (arc ? "" : "s") && pin?.keyEquivalent == (arc ? "d" : "")
                  && bookmark?.keyEquivalent == (arc ? "" : "d"), "⌘S / ⌘D follow the preset")
        }

        func tabs() {
            let before = model.allTabs.count
            _ = menu(#selector(BrowserWindowController.newTab(_:)))
            if preset.newTabOpensCommandBar {
                check(controller.commandBarView?.mode == .newTab, "⌘T opens the command bar")
                controller.commandBarView?.testType("about:blank#typed")
                controller.commandBarView?.testCommit()
                check(model.allTabs.count == before + 1 && model.selectedTab?.url?.absoluteString.hasSuffix("#typed") == true,
                      "command bar opens a new tab (\(model.allTabs.count - before), \(String(describing: model.selectedTab?.url)))")
            } else {
                check(model.allTabs.count == before + 1 && model.selectedTab?.isNewTabPage == true, "⌘T opens a New Tab Page")
                model.selectedTab?.load(URL(string: "about:blank#typed")!)
                controller.showSelectedTab()
            }
            let tab = model.selectedTab
            check(menu(#selector(BrowserWindowController.closeTab(_:))) && model.allTabs.count == before, "⌘W closes the tab")
            let reopened = menu(#selector(BrowserWindowController.reopenClosedTab(_:)))
            check(reopened && model.allTabs.count == before + 1 && model.selectedTab?.url?.absoluteString.hasSuffix("#typed") == true,
                  "⇧⌘T reopens it (\(reopened), \(model.allTabs.count - before), \(String(describing: model.selectedTab?.url)))")
            check(tab !== model.selectedTab, "reopened as a new tab object")
            guard let current = model.selectedTab else { check(false, "a tab is selected"); return }
            menu(#selector(BrowserWindowController.togglePin(_:)))
            check(current.kind == .pinned, "Pin Tab")
            menu(#selector(BrowserWindowController.togglePin(_:)))
            check(current.kind == .normal, "Unpin Tab")
            controller.showSelectedTab()
            check(menu(#selector(BrowserWindowController.toggleMute(_:))) && current.isMuted, "Mute Tab")
            menu(#selector(BrowserWindowController.toggleMute(_:)))
            check(!current.isMuted, "Unmute Tab")
            let count = model.allTabs.count
            check(menu(#selector(BrowserWindowController.duplicateTab(_:))) && model.allTabs.count == count + 1
                  && model.selectedTab?.url == current.url && model.selectedTab !== current, "Duplicate Tab")
        }

        func groups() {
            guard let tab = model.selectedTab else { check(false, "groups: a tab is selected"); return }
            if preset.showsTabGroups {
                check(menu(#selector(BrowserWindowController.addTabToNewGroup(_:))) && model.group(for: tab) != nil, "Add Tab to New Group")
                let group = model.group(for: tab)
                check(menu(#selector(BrowserWindowController.toggleGroupCollapsed(_:))) && group?.isCollapsed == true, "Collapse Group")
                // Collapsing moves the selection out of the group; selecting a tab in it again expands it.
                model.select(tab)
                if group?.isCollapsed == true { menu(#selector(BrowserWindowController.toggleGroupCollapsed(_:))) }
                check(group?.isCollapsed == false, "Expand Group")
                check(menu(#selector(BrowserWindowController.setTabGroupColor(_:)), represented: TabGroupColor.allCases.last!.rawValue)
                      && group?.color == TabGroupColor.allCases.last, "Group color")
                check(menu(#selector(BrowserWindowController.ungroupTabs(_:))) && model.group(for: tab) == nil, "Ungroup")
            } else {
                check(!enabled(#selector(BrowserWindowController.addTabToNewGroup(_:))), "tab groups disabled (Arc uses folders)")
            }
        }

        func split() {
            if model.allTabs.count < 2 { _ = makeTab("second") }
            check(menu(#selector(BrowserWindowController.addSplitView(_:))) && controller.commandBarView?.mode == .split,
                  "Add Split View asks for the other page")
            controller.commandBarView?.testType("about:blank#split")
            controller.commandBarView?.testCommit()
            let group = controller.splitsIfLoaded?.visible
            check(group?.tabs.count == 2 && controller.webContainer.pageView === controller.splitsIfLoaded?.view, "split view shown")
            let panes = group?.tabs.allSatisfy { tab in
                tab.webView.map { webView in controller.splits.view.pane(for: tab).map { webView.superview === $0 } ?? false } ?? false
            } ?? false
            check(panes, "both panes show their page")
            let divider = controller.splits.view.subviews.compactMap { $0 as? SplitDivider }.first
            let grip = preset == .arc ? NSSize(width: 2, height: 24) : NSSize(width: 3, height: 32)
            check(divider?.gripSize == grip && (divider?.bounds.width ?? 0) > grip.width, "split grip inside its drag target")
            check(group?.tabs.allSatisfy(\.keepAlive) == true, "panes kept alive")
        }

        func splitClose() {
            let selected = model.selectedTab
            check(menu(#selector(BrowserWindowController.closeSplitView(_:))) && controller.splitsIfLoaded?.visible == nil,
                  "Close Split View")
            check(controller.webContainer.pageView === selected?.webView && model.selectedTab === selected, "single page again")
            // ⌘W in a split closes the focused pane; its partner stays.
            guard let first = model.selectedTab else { return }
            let second = makeTab("pane")
            controller.splits.makeSplit(first, second, focus: second)
            menu(#selector(BrowserWindowController.closeTab(_:)))
            check(controller.splitsIfLoaded?.visible == nil && model.selectedTab === first && !model.allTabs.contains(second),
                  "⌘W in a split keeps the partner")
        }

        func peek() {
            let pinned = Tab(url: URL(string: "https://mail.example.com/inbox"))
            model.insert(pinned, select: false)
            model.move(pinned, to: .pinned, index: .max)
            check(model.peekPolicy?(pinned, URL(string: "https://github.com/x")!) == true
                  && model.peekPolicy?(pinned, URL(string: "https://accounts.example.com/")!) == false, "Peek policy")
            model.close(pinned)
            if model.allTabs.contains(pinned) { model.move(pinned, to: .tabs, index: 0); model.close(pinned) }
            guard let opener = model.selectedTab else { return }
            let count = model.allTabs.count
            let preview = Tab(url: URL(string: "about:blank#peek"))
            preview.owner = model
            model.showPeek?(preview, opener)
            check(controller.peek?.tab === preview && controller.webContainer.overlay === controller.peek, "Peek shown over the page")
            check(controller.targetTab === preview && !enabled(#selector(BrowserWindowController.showFindBar(_:))),
                  "page commands target the Peek")
            menu(#selector(BrowserWindowController.closeTab(_:)))
            check(controller.peek == nil && model.allTabs.count == count && model.selectedTab === opener, "⌘W closes the Peek")
            let kept = Tab(url: URL(string: "about:blank#kept"))
            kept.owner = model
            model.showPeek?(kept, opener)
            check(menu(#selector(BrowserWindowController.openPeekInTab(_:))) && model.allTabs.contains(kept)
                  && model.selectedTab === kept && controller.peek == nil, "Open Peek as Tab")
        }

        func commandBar() {
            check(menu(#selector(BrowserWindowController.openCommandBar(_:))) && controller.commandBarView != nil, "⌘K opens the command bar")
            controller.commandBarView?.testType("duplicate tab")
            check(controller.commandBarView?.suggestions.first?.kind == .command, "commands are offered")
            let count = model.allTabs.count
            controller.commandBarView?.testCommit()
            check(controller.commandBarView == nil && model.allTabs.count == count + 1, "a command runs and the bar closes")
            controller.showCommandBar(.newTab)
            if let bar = controller.commandBarView {
                // Typing a valid URL that matches a command word keeps the URL at row 0,
                // and hovering another row never hijacks Return away from row 0.
                let decoy = model.newTab(url: URL(string: "https://copy.example/decoy"), select: false)
                bar.testType("copy.example")
                check(bar.suggestions.first?.kind == .url && bar.suggestions.first?.url?.absoluteString == "https://copy.example",
                      "typed URL stays row 0 over matching commands and open tabs")
                if bar.suggestions.count > 1 {
                    bar.testHoverRow(1)
                    check(bar.testSelectedIndex == 0, "hovering row 1 in command bar keeps row 0 selected")
                }
                let beforeHoverCommit = model.allTabs.count
                bar.testCommit()
                let openedURL = model.selectedTab?.url
                check(model.allTabs.count == beforeHoverCommit + 1
                      && openedURL?.host == "copy.example" && openedURL?.path != "/decoy"
                      && model.selectedTab !== decoy,
                      "Return after hover opens row 0 instead of the hovered row (delta=\(model.allTabs.count - beforeHoverCommit), url=\(openedURL?.absoluteString ?? "nil"))")
                if let opened = model.selectedTab, opened !== decoy { model.close(opened) }
                model.close(decoy)
            }
            controller.showCommandBar(.newTab)
            if let window = controller.window,
               let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                          charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                check(controller.handleSharedKeyEquivalent(esc), "Esc key event handled by command bar")
            } else {
                controller.dismissCommandBar()
            }
            check(controller.commandBarView == nil, "Esc closes the command bar")
            controller.showCommandBar(.newTab)
            if let bar = controller.commandBarView, let window = controller.window {
                bar.layoutSubtreeIfNeeded()
                let outside = NSPoint(x: 4, y: 4)
                let hit = bar.hitTest(bar.convert(outside, from: nil))
                check(hit != nil, "click outside panel hits the command bar backdrop")
                if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: outside, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) {
                    hit?.mouseDown(with: down)
                }
            }
            check(controller.commandBarView == nil, "clicking outside closes the command bar")
        }

        func recentTabs() {
            let a = makeTab("recentA"), b = makeTab("recentB")
            model.select(a)
            model.select(b)
            check(controller.recentTabs(limit: 2) == [b, a], "recent tabs in MRU order")
            if preset.controlTabShowsRecentTabs {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
                                             windowNumber: controller.window?.windowNumber ?? 0, context: nil, characters: "\t",
                                             charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
                check(controller.handleSharedKeyEquivalent(event), "⌃Tab opens the switcher")
            } else {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
                                             windowNumber: controller.window?.windowNumber ?? 0, context: nil, characters: "\t",
                                             charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
                check(!controller.handleSharedKeyEquivalent(event), "⌃Tab stays Next Tab")
                menu(#selector(BrowserWindowController.showRecentTabs(_:)))
            }
            check(controller.tabSwitcherView?.highlightedTab === a, "switcher highlights the previous tab")
            controller.finishSwitcher(commit: true)
            check(model.selectedTab === a && controller.tabSwitcherView == nil, "releasing ⌃ switches")
            // The highlighted tab closes while ⌃ is held (the page closed itself, an agent closed it):
            // releasing ⌃ keeps the tab in front instead of selecting a tab that is gone.
            model.select(b)
            controller.handleSwitcherKey(backward: false)
            if controller.tabSwitcherView?.highlightedTab === a { model.close(a) }
            controller.finishSwitcher(commit: true)
            check(model.selectedTab === b && controller.tabSwitcherView == nil,
                  "releasing ⌃ after the highlighted tab closed keeps the tab in front (\(model.selectedTab?.title ?? "none"))")
            if model.selectedTab == nil { model.select(b) }
        }

        func spaces() {
            let spaces = model.spaces.count
            let tab = model.selectedTab
            controller.createSpace(named: "Parity")
            check(model.spaces.count == spaces + 1 && model.currentSpace.name == "Parity", "New Space")
            check(preset.isSidebarStyle || model.selectedTab != nil, "a new space shows a tab")
            check(model.stripTabs.allSatisfy { model.favorites.contains($0) || model.space(of: $0) === model.currentSpace },
                  "the strip shows the current space's tabs")
            menu(#selector(BrowserWindowController.selectSpaceItem(_:)), tag: 0)
            check(model.currentSpaceIndex == 0 && model.selectedTab === tab, "Switch to Space")
            if let tab {
                menu(#selector(BrowserWindowController.moveTabToSpaceItem(_:)), tag: spaces)
                check(model.space(of: tab) === model.spaces[spaces], "Move Tab to Space")
                model.select(tab)
            }
            check(model.currentSpace.name == "Parity", "selecting the moved tab follows it")
            // Selecting a tab of another space (Switch to Tab, ⌃Tab, Tab Search) brings that space to the
            // front: a tab that isn't its selected one, then one that is.
            let parity = model.currentSpaceIndex, away = parity == 0 ? 1 : 0
            let first = makeTab("space-first", select: true)
            let second = makeTab("space-second")
            func shown(_ tab: Tab) -> String {
                let page = tab.webView != nil && controller.webContainer.pageView === tab.webView
                let strip = (controller.chrome as? BraveChrome).map { $0.strip.order.map(\.id) == model.stripTabs.map(\.id) } ?? true
                return "page \(page), strip \(strip), space \(model.currentSpaceIndex == parity)"
            }
            controller.switchToSpace(at: away)
            let here = makeTab("space-here", select: true)
            controller.activate(second)
            check(model.selectedTab === second && shown(second) == "page true, strip true, space true",
                  "selecting another space's tab shows it and its space (\(shown(second)))")
            controller.switchToSpace(at: away)
            check(model.selectedTab === here, "…and back")
            controller.activate(second)
            check(model.selectedTab === second && shown(second) == "page true, strip true, space true",
                  "selecting another space's selected tab shows it and its space (\(shown(second)))")
            for tab in [first, second, here] { model.close(tab) }
            // Through the other space, so the chrome shows the space the model is on whatever happened above.
            controller.switchToSpace(at: away)
            controller.switchToSpace(at: parity)
            menu(#selector(BrowserWindowController.nextSpace(_:)))
            check(model.currentSpaceIndex == (spaces + 1) % model.spaces.count, "Next Space")
            menu(#selector(BrowserWindowController.selectSpaceItem(_:)), tag: spaces)
            menu(#selector(BrowserWindowController.deleteSpace(_:)))
            check(model.spaces.count == spaces, "Delete Space")
            if model.allTabs.isEmpty || model.selectedTab == nil { _ = makeTab("after-spaces", select: true) }
        }

        func panels() {
            let side = #selector(FeatureCommands.toggleBraveSidebar(_:))
            if preset.isSidebarStyle {
                check(menu(side) && BraveSidebar.isVisible(controller: controller), "Show Side Panel")
                menu(side)
                check(!BraveSidebar.isVisible(controller: controller), "Hide Side Panel")
            } else {
                check(!enabled(side) && !BraveSidebar.isVisible(controller: controller), "no side panel outside Arc")
            }
            controller.showSelectedTab()
            check(menu(#selector(BrowserWindowController.showFindBar(_:))) && controller.webContainer.isFindBarVisible, "Find bar")
            controller.webContainer.findBar.onClose?()
            check(!controller.webContainer.isFindBarVisible, "Find bar closes")
        }

        private var windowsBefore = 0
        func privateWindow() {
            windowsBefore = app.windows.count
            check(menu(#selector(AppDelegate.newPrivateWindow(_:))) && app.windows.count == windowsBefore + 1
                  && app.windows.last?.model.isPrivate == true, "New Private Window")
            let chrome = app.windows.last?.chrome.map { ObjectIdentifier(type(of: $0)) }
            check(chrome == ObjectIdentifier(BrowserWindowController.chromeType(for: preset)), "private window uses the preset")
        }

        func privateWindowClosed() {
            if let window = app.windows.last, window !== controller { window.window?.close() }
            check(app.windows.count == windowsBefore, "private window closed")
        }

        /// Settings open as one reused tab in every preset (never a window), from the
        /// menu bar (⌘,), the command bar, Brave's ⋮ menu and section links.
        func settings() {
            let before = model.allTabs.count
            let settingsTabs = { self.model.allTabs.filter { Settings.isSettings($0.url) } }
            check(menu(#selector(AppDelegate.showSettings(_:))) && Settings.isSettings(model.selectedTab?.url)
                  && model.allTabs.count == before + 1, "Settings… (⌘,) opens a settings tab")
            menu(#selector(AppDelegate.showSettings(_:)))
            controller.commandSuggestions(matching: "settings").first { $0.title == "Settings" }?.action?()
            if let item = AppMenu.build(controller: controller).items.first(where: { $0.title == "Settings" }), let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
            controller.openSettings(section: "shields")
            check(settingsTabs().count == 1 && model.allTabs.count == before + 1 && Settings.isSettings(model.selectedTab?.url),
                  "⌘, / command bar / ⋮ menu / section links reuse the settings tab")
            let others = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
                && !($0.windowController is BrowserWindowController) }
            check(others.isEmpty, "settings never open a separate window (\(others.map(\.title)))")
            for tab in settingsTabs() { model.close(tab) }
        }

        func bars() {
            let bookmarks = Preferences.shared.showBookmarksBar
            if preset.hasTabStrip {
                check(menu(#selector(BrowserWindowController.toggleBookmarksBar(_:))) && Preferences.shared.showBookmarksBar != bookmarks,
                      "Always Show Bookmarks Bar")
                menu(#selector(BrowserWindowController.toggleBookmarksBar(_:)))
                check(Preferences.shared.showBookmarksBar == bookmarks, "toggled back")
            } else {
                check(!enabled(#selector(BrowserWindowController.toggleBookmarksBar(_:))), "bookmarks bar disabled (Arc's sidebar)")
            }
            // Vertical tabs are Arc's sidebar only: no option in the tab-strip presets
            // (View ▸ Interface ▸ Vertical switches to that layout).
            let vertical = MenuKeys.items(in: NSApp.mainMenu).filter {
                $0.title.localizedCaseInsensitiveContains("vertical") && $0.action != #selector(AppDelegate.switchInterface(_:))
            }
            check(vertical.isEmpty, "no vertical tabs menu item (\(vertical.map(\.title)))")
            check(enabled(#selector(BrowserWindowController.toggleSidebar(_:))) == preset.isSidebarStyle,
                  "Toggle Sidebar only in Arc (the only preset with a sidebar)")
        }

        private var readerTab: Tab?
        func readerLoad() {
            // A simulated load is a `data:` page there. ChromiumParitySelfTest reads a served article instead.
            guard EngineMode.running == .webkit else { return }
            let tab = model.newTab(url: nil)
            readerTab = tab
            let words = (0..<40).map { _ in "Kite reads this paragraph as an article, with enough words to pass the check." }
            let body = words.map { "<p>\($0) \($0) \($0)</p>" }.joined()
            let html = "<html><head><title>Parity article</title></head><body><article><h1>Parity</h1>\(body)</article></body></html>"
            let webView = tab.makeWebView()
            controller.showSelectedTab()
            webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://parity.example/article")!), responseHTML: html)
        }

        func readerEnter() {
            guard let tab = readerTab else { return }
            check(ReaderMode.isAvailable(tab), "reader mode available on an article")
            check(menu(#selector(FeatureCommands.toggleReaderMode(_:))), "Reader Mode command")
        }

        func readerCheck() {
            guard let tab = readerTab else { return }
            check(ReaderMode.isActive(tab), "reader mode shows")
            menu(#selector(FeatureCommands.toggleReaderMode(_:)))
            model.close(tab)
            readerTab = nil
            // Leave a few plain tabs for the next preset.
            while model.allTabs.count > 6, let last = model.currentSpace.tabs.last { model.close(last) }
        }
    }
}
#endif
