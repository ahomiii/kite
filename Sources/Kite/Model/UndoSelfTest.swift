#if DEBUG
import AppKit
import WebKit

/// ⌘Z / ⇧⌘Z for browser actions (Model/BrowserUndo.swift, UI/UndoCommands.swift), in
/// both layouts. Every covered action: ⌘Z puts the window back exactly (tab order,
/// groups, folders, spaces, pinned and favorites, selection, splits) and ⇧⌘Z does it
/// again; closed tabs come back from records with a new web view (the old one is
/// gone: weak reference); text fields and focused page inputs keep their own undo;
/// agents' tool calls and synthesized ⌘Z never touch the user's stack.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteUndoSelfTest YES
///
/// data: pages only, no network. Prints "UNDO SELFTEST: n passed, m failed".
@MainActor
enum UndoSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteUndoSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            let runner = Runner(app: app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("UNDO SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var log: [String] = []
        var passed = 0, failed = 0
        var preset = Interface.brave
        var controller: BrowserWindowController!
        var model: BrowserModel { controller.model }
        var window: BrowserWindow { controller.browserWindow }
        var center: UndoCenter { .shared }
        var kite: KiteApplication? { NSApp as? KiteApplication }

        init(app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(preset.rawValue): \(name)") }
            else { failed += 1; log.append("  FAIL \(preset.rawValue): \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        /// A few run-loop turns: what changed settles into the undo stack.
        func tick() async { await sleep(0.06) }

        /// ⌘Z and ⇧⌘Z without a focused page. With one, Kite first asks the page whether a text field
        /// has the focus (`textEditing` checks that) and gives it 0.4 s: on a busy Mac a page whose
        /// process has just started answers after the test has moved on.
        func browserUndo() { window.makeFirstResponder(nil); window.undo(nil) }
        func browserRedo() { window.makeFirstResponder(nil); window.redo(nil) }

        func page(_ title: String, body: String = "") -> URL {
            URL(string: "data:text/html;charset=utf-8," + "<title>\(title)</title><h1>\(title)</h1>\(body)"
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
        }

        func js(_ webView: WKWebView?, _ body: String) async -> Any? {
            guard let webView else { return nil }
            return try? await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func waitForLoad(_ tab: Tab, timeout: Double = 8) async {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let webView = tab.webView, !webView.isLoading, webView.url != nil { return }
                await sleep(0.05)
            }
        }

        // MARK: State

        func short(_ id: UUID?) -> String { id.map { String($0.uuidString.prefix(4)) } ?? "-" }

        /// Everything undo must restore, as text (tab ids survive close and reopen).
        func signature(_ model: BrowserModel? = nil) -> String {
            let model = model ?? self.model
            var lines = ["favorites " + model.favorites.map { short($0.id) }.joined(separator: " ")]
            for space in model.spaces {
                let pinned = space.pinned.map { "\(short($0.id))\($0.kind == .favorite ? "F" : "")\($0.folderID.map { "/" + short($0) } ?? "")" }
                let tabs = space.tabs.map { "\(short($0.id))\($0.groupID.map { "@" + short($0) } ?? "")\($0.isMuted ? "m" : "")" }
                let folders = space.folders.map { "\(short($0.id)):\($0.name):\($0.position)" }
                lines.append("space \(space.name)\(space === model.currentSpace ? "*" : "") \(space.icon) sel=\(short(space.selectedTabID))")
                lines.append("  pinned \(pinned.joined(separator: " ")) folders \(folders.joined(separator: " "))")
                lines.append("  tabs \(tabs.joined(separator: " "))")
            }
            let groups = model.groups.map { "\(short($0.id)):\($0.title):\($0.color.rawValue)" }.sorted()
            lines.append("groups \(groups.joined(separator: " "))")
            let splits = (app.windows.first { $0.model === model }?.splitsIfLoaded?.groups ?? []).map { $0.tabs.map { short($0.id) }.joined(separator: "|") }
            lines.append("splits \(splits.joined(separator: " "))")
            return lines.joined(separator: "\n")
        }

        func bookmarks() -> String {
            BookmarkStore.shared.bar.children?.map { "\($0.title)\($0.isFolder ? "[\($0.children?.map(\.title).joined(separator: ",") ?? "")]" : "")" }
                .joined(separator: " ") ?? ""
        }

        /// Tab `i` of the last fresh window, by id: undo brings closed tabs back as new objects.
        var ids: [UUID] = []
        func t(_ index: Int) -> Tab { model.tab(id: ids[index]) ?? Tab(url: nil) }
        func g(_ id: UUID) -> TabGroup { model.group(id: id) ?? TabGroup(color: .grey) }

        /// A new window with tabs T0…, the first selected; everything else closed, stacks empty.
        @discardableResult
        func freshWindow(tabs count: Int, isPrivate: Bool = false) async -> [Tab] {
            for other in app.windows { other.window?.close() }
            await tick()
            let model = BrowserModel(isPrivate: isPrivate)
            controller = app.openWindow(model: model)
            var tabs: [Tab] = []
            for index in 0..<count { tabs.append(model.newTab(url: page("T\(index)"), select: index == 0)) }
            // Arc lists new tabs first: keep T0… in strip order either way.
            model.currentSpace.tabs = tabs
            model.structureDidChange()
            controller.showSelectedTab()
            kite?.testKeyWindow = window
            await tick()
            model.undo.resetForTesting()
            center.resetForTesting()
            window.makeFirstResponder(nil)
            ids = tabs.map(\.id)
            return tabs
        }

        /// action → ⌘Z gives the state before → ⇧⌘Z gives the state after.
        func roundTrip(_ name: String, _ title: String, model target: BrowserModel? = nil,
                       state: (() -> String)? = nil, _ action: () -> Void) async {
            let current = { state?() ?? self.signature(target) }
            await tick()
            window.makeFirstResponder(nil)
            let before = current()
            action()
            await tick()
            let after = current()
            check(before != after, "\(name): the action changed something")
            let item = NSMenuItem(title: "Undo", action: #selector(BrowserWindow.undo(_:)), keyEquivalent: "z")
            let enabled = window.validateMenuItem(item)
            check(enabled && item.title == "Undo \(title)", "\(name): Edit menu shows “Undo \(title)” (\(item.title), \(enabled))")
            window.makeFirstResponder(nil)   // the browser's ⌘Z (the page path is checked on its own)
            window.undo(nil)
            await tick()
            let undone = current()
            check(undone == before, "\(name): ⌘Z restores it exactly" + (undone == before ? "" : "\n--- before\n\(before)\n--- after undo\n\(undone)"))
            let redoItem = NSMenuItem(title: "Redo", action: #selector(BrowserWindow.redo(_:)), keyEquivalent: "Z")
            _ = window.validateMenuItem(redoItem)
            check(redoItem.title == "Redo \(title)", "\(name): Edit menu shows “Redo \(title)” (\(redoItem.title))")
            window.makeFirstResponder(nil)   // the browser's ⌘Z (the page path is checked on its own)
            window.redo(nil)
            await tick()
            let redone = current()
            check(redone == after, "\(name): ⇧⌘Z redoes it" + (redone == after ? "" : "\n--- after\n\(after)\n--- after redo\n\(redone)"))
        }

        // MARK: Run

        func run() async {
            Preferences.shared.agentTabsVisible = false
            for preset in [Interface.brave, .arc] {
                self.preset = preset
                log.append("[\(preset.rawValue)]")
                Preferences.shared.interface = preset
                await sleep(0.3)
                await tabActions()
                await tabRegressions()
                await groupActions()
                await reopenInPlace()
                if preset == .arc { await splitPinnedFromOtherSpace() }
                await spaceActions()
                if preset == .arc { await folderActions(); await archive() }
                await splitView()
                await reopenFromRecord()
                await windows()
                await globalStores()
                await privateWindow()
                await textEditing()
                await agents()
                await limit()
            }
        }

        func tabActions() async {
            await freshWindow(tabs: 6)
            model.select(t(2))
            await roundTrip("close the selected tab (⌘W)", "Close Tab") { controller.closeTab(nil) }
            check(!model.recentlyClosed.contains { $0.id == ids[2] } || model.tab(id: ids[2]) == nil,
                  "⇧⌘T's list and the stack agree (no tab twice)")
            browserUndo(); await tick()
            check(model.tab(id: ids[2]) != nil && !model.recentlyClosed.contains { $0.id == ids[2] },
                  "a tab ⌘Z reopened is no longer offered by ⇧⌘T")
            model.select(t(1))
            await roundTrip("Close Other Tabs", "Close Other Tabs") { controller.closeOtherTabs(nil) }
            browserUndo(); await tick()
            await roundTrip("close several tabs (tab menu)", "Close Tabs") { for tab in [t(3), t(4)] { model.close(tab) } }
            browserUndo(); await tick()
            await roundTrip("drag a tab to another place", "Move Tab") { model.move(t(0), to: .tabs, index: 4) }
            await roundTrip("pin", "Pin Tab") { model.togglePin(t(3)) }
            await roundTrip("unpin", "Unpin Tab") { model.togglePin(t(3)) }
            await roundTrip("add to favorites", "Add to Favorites") { model.move(t(4), to: .favorites, index: 0) }
            await roundTrip("remove from favorites", "Remove from Favorites") { model.move(t(4), to: .tabs, index: 1) }
            await roundTrip("mute", "Mute Tab") { t(5).setMuted(true) }
            await roundTrip("duplicate", "Duplicate Tab") { model.duplicate(t(1)) }
            model.togglePin(t(0))
            await tick()
            await roundTrip("Clear (unpinned tabs)", "Clear Tabs") { model.clearTodayTabs() }
            browserUndo(); await tick()
            model.close(t(5))
            await tick()
            await roundTrip("⇧⌘T (Reopen Closed Tab)", "Reopen Closed Tab") { model.reopenClosedTab() }
        }

        /// Bugs fixed once: mute set on a sleeping tab reaches its web view; a discarded
        /// tab has no stale speaker icon; closing several tabs from the tab menu or Close
        /// Group never walks the selection through the tabs that are closing.
        func tabRegressions() async {
            await freshWindow(tabs: 5)
            let sleeper = t(3)
            check(!sleeper.isLive, "a tab never shown has no web view")
            sleeper.setMuted(true)
            model.select(sleeper)
            controller.showSelectedTab()
            if let webView = sleeper.webView, !Tab.mutesAllPages, !WebKitPrivate.muteVerificationPages,
               webView.responds(to: NSSelectorFromString("_mediaMutedState")) {
                check((webView.value(forKey: "_mediaMutedState") as? UInt ?? 0) != 0, "a tab muted while asleep is muted once it has a page")
            } else {
                log.append("  skip \(preset.rawValue): muted-while-asleep page state (every page is muted in this run)")
            }
            model.select(t(0))
            sleeper.isAudible = true
            sleeper.discard(evenIfAudible: true)
            check(!sleeper.isLive && !sleeper.isAudible, "a tab discarded while playing shows no speaker icon")

            var selections = 0
            func countingSelections(_ action: () -> Void) {
                selections = 0
                let token = model.observe { if case .selection = $0 { selections += 1 } }
                action()
                model.removeObserver(token)
            }
            if preset.hasTabStrip {
                model.select(t(1))
                await tick()
                let menu = TabContextMenu.build(for: t(4), controller: controller)
                countingSelections {
                    if let index = menu.items.firstIndex(where: { $0.title == "Close Other Tabs" }) { menu.performActionForItem(at: index) }
                }
                check(model.currentSpace.tabs.map(\.id) == [ids[4]] && model.selectedTab?.id == ids[4] && selections == 1,
                      "tab menu ▸ Close Other Tabs selects the kept tab once (\(selections) selections)")
                browserUndo(); await tick()
            }
            let group = model.createGroup(with: [t(1), t(2), t(3)])
            model.select(t(1))
            await tick()
            countingSelections { controller.closeTabGroup(nil) }
            check(model.group(id: group.id) == nil && model.selectedTab?.id == ids[4] && selections == 1,
                  "Close Group selects a tab outside the group once (\(selections) selections)")

            // Vertical leaves nothing selected once Clear closed every Today tab; switching to
            // Horizontal then must not show a tab strip over an empty page area.
            if preset == .arc {
                await freshWindow(tabs: 2)
                model.clearTodayTabs()
                await tick()
                check(model.selectedTab == nil, "Vertical: nothing selected after Clear")
                Preferences.shared.interface = .brave
                await sleep(0.3)
                check(model.selectedTab != nil && controller.webContainer.pageView != nil,
                      "switching to Horizontal with nothing selected shows a tab")
                Preferences.shared.interface = .arc
                await sleep(0.3)
            }
        }

        func groupActions() async {
            await freshWindow(tabs: 6)
            var made: TabGroup?
            await roundTrip("new group", "Add to New Group") { made = model.createGroup(with: [t(1), t(2)]) }
            guard let id = made?.id else { return }
            var group: TabGroup { g(id) }
            await roundTrip("add to group", "Add Tab to Group") { model.add(t(4), to: group) }
            await roundTrip("remove from group", "Remove from Group") { model.removeFromGroup(t(1)) }
            await roundTrip("rename group", "Rename Group") { model.updateGroup(group, title: "Work") }
            await roundTrip("recolour group", "Change Group Color") { model.updateGroup(group, color: group.color == .red ? .blue : .red) }
            await roundTrip("drag a group", "Move Group") { model.moveGroup(group, toIndex: 0) }
            await roundTrip("ungroup", "Ungroup") { model.ungroup(group) }
            browserUndo(); await tick()
            check(model.group(id: id) != nil && model.tabs(in: group).count == 2, "ungroup undone: the same group (id, name, color) is back")
            await roundTrip("close group", "Close Group") { TabGroupActions.closeGroup(group, in: controller) }
        }

        /// ⇧⌘T: a pinned tab comes back pinned, a grouped one into its group, and no other tab's group changes.
        func reopenInPlace() async {
            func state(_ tab: Tab?) -> String { tab.map { "\($0.kind) \($0.homeURL?.absoluteString.suffix(20) ?? "-") \(short($0.groupID))" } ?? "gone" }
            func order() -> [UUID] { model.currentSpace.tabs.map(\.id) }
            if preset.hasTabStrip {
                await freshWindow(tabs: 1)   // an older closed window ⇧⌘T must not bring back
                let closedBefore = window
                await freshWindow(tabs: 5)
                _ = closedBefore
                for i in 0..<3 { model.move(t(i), to: .pinned, index: .max) }
                model.move(t(3), to: .favorites, index: 0)
                for (index, name) in [(1, "pinned tab"), (3, "favorite")] {
                    let before = signature(), was = state(t(index)), windows = app.windows.count
                    model.select(t(index))
                    await tick()
                    controller.closeTab(nil)
                    await tick()
                    check(model.tab(id: ids[index]) == nil && model.recentlyClosed.first?.id == ids[index], "closing a \(name) lists it for ⇧⌘T")
                    controller.reopenClosedTab(nil)
                    await tick()
                    check(state(model.tab(id: ids[index])) == was && model.selectedTab?.id == ids[index] && app.windows.count == windows,
                          "⇧⌘T brings a \(name) back as it was (\(state(model.tab(id: ids[index]))))")
                    let after = signature()
                    model.select(t(4)); model.select(t(0)); await tick()
                    check(before.components(separatedBy: "\n").filter { !$0.contains("sel=") } == after.components(separatedBy: "\n").filter { !$0.contains("sel=") },
                          "…in its old place\n\(before)\n\(after)")
                }
                model.select(t(2))
                controller.closeTab(nil)
                await tick()
                await roundTrip("reopen a pinned tab", "Reopen Closed Tab") { model.reopenClosedTab() }

                // The window's last tab: its window comes back with it pinned.
                await freshWindow(tabs: 1)
                model.move(t(0), to: .pinned, index: 0)
                await tick()
                let id = ids[0], count = app.windows.count
                if let entry = model.currentSpace.pinned.first.map({ $0.record }), entry.kind == .pinned {
                    model.close(t(0))
                    for tab in model.allTabs where tab.url == nil { model.close(tab) }
                    window.close()
                    await tick()
                    ClosedWindows.reopen(app)
                    await tick()
                    let back = app.windows.map(\.model).first { $0.tab(id: id) != nil }
                    check(app.windows.count <= max(count, 1) && back?.currentSpace.pinned.first?.id == id && back?.currentSpace.tabs.isEmpty == true,
                          "a window closed with its last, pinned tab reopens with it pinned")
                }
            }

            await freshWindow(tabs: 6)
            let group = model.createGroup(with: [t(1), t(2)]), id = group.id
            model.close(t(1))
            let link = model.newTab(url: page("Link"), select: false, after: t(0))
            await tick()
            model.reopenClosedTab()
            await tick()
            check(link.groupID == nil && t(1).groupID == id && t(2).groupID == id && order() == [ids[0], link.id, ids[1], ids[2], ids[3], ids[4], ids[5]],
                  "⇧⌘T of a grouped tab leaves a tab opened beside the group out of it (\(order().map(short)))")
            model.close(t(1))
            model.moveGroup(g(id), toIndex: 5)
            await tick()
            model.reopenClosedTab()
            await tick()
            check(t(1).groupID == id && t(2).groupID == id && model.tabs(in: g(id)).map(\.id) == [ids[1], ids[2]], "⇧⌘T finds the group where it is now")
            model.close(t(3))
            model.moveGroup(g(id), toIndex: order().firstIndex(of: ids[4])! - 1)
            await tick()
            model.reopenClosedTab()
            await tick()
            check(t(3).groupID == nil && model.tabs(in: g(id)).map(\.id) == [ids[1], ids[2]], "⇧⌘T of a tab without a group never lands inside one (\(order().map(short)))")
        }

        /// Split view with a tab pinned in another space: that tab stays pinned where it is.
        func splitPinnedFromOtherSpace() async {
            await freshWindow(tabs: 5)
            model.addSpace(name: "Work", icon: "star.fill")
            for i in [3, 4] { model.move(t(i), toSpaceAt: 1) }
            model.move(t(3), to: .pinned, index: 0)
            model.select(t(4))
            model.selectSpace(at: 0)
            model.select(t(1))
            await tick()
            model.undo.resetForTesting()
            let home = t(3).homeURL, work = model.spaces[1]
            for leftSide in [false, true] {
                await roundTrip("split with another space's pinned tab (\(leftSide ? "left" : "right"))", "Split View") {
                    controller.splits.drop(t(3), leftSide: leftSide)
                }
                check(home != nil && t(3).homeURL == home && t(3).kind == .pinned && work.pinned.map(\.id) == [ids[3]],
                      "…it stays pinned in its space, with its home page")
                let panes = controller.splits.groups.last?.tabs ?? []
                let (copy, current) = leftSide ? (panes.first, panes.last) : (panes.last, panes.first)
                check(work.selectedTabID == ids[4] && panes.count == 2 && current?.id == ids[1] && copy?.url == t(3).url && copy?.kind == .normal
                      && model.currentSpace === model.spaces[0] && model.selectedTab === copy, "…and its page opens beside the current tab, in this space")
                browserUndo(); await tick()
                check(controller.splits.groups.isEmpty && model.spaces[0].tabs.count == 3, "…and ⌘Z takes the copy away")
            }
        }

        func spaceActions() async {
            await freshWindow(tabs: 4)
            await roundTrip("new space", "New Space") { model.addSpace(name: "Work", icon: "star.fill") }
            model.selectSpace(at: 0)
            await tick()
            await roundTrip("move a tab to another space", "Move Tab to Space") { model.move(t(1), toSpaceAt: 1) }
            await roundTrip("rename space", "Edit Space") {
                model.spaces[1].name = "Later"
                model.updateSpace(model.spaces[1])
            }
            await roundTrip("delete a space with tabs", "Delete Space") { model.removeSpace(at: 1) }
        }

        func folderActions() async {
            await freshWindow(tabs: 5)
            for i in 0..<3 { model.move(t(i), to: .pinned, index: .max) }
            await tick()
            model.undo.resetForTesting()
            var made: PinnedFolder?
            await roundTrip("new folder", "New Folder") { made = model.arcNewFolder(with: [t(1)]) }
            guard let id = made?.id else { return }
            var folder: PinnedFolder { model.currentSpace.folder(id: id) ?? PinnedFolder(name: "missing") }
            await roundTrip("rename folder", "Rename Folder") { model.arcRename(folder, to: "Reading") }
            await roundTrip("move a tab into a folder", "Move Tab to Folder") { model.arcMove(t(2), toFolder: folder, index: 0) }
            await roundTrip("move a pinned tab", "Move Tab") { model.arcMoveToPinned(t(1), index: 0) }
            await roundTrip("move a Today tab into a folder", "Move Tab to Folder") { model.arcMove(t(4), toFolder: folder, index: 1) }
            await roundTrip("remove folder (keep tabs)", "Remove Folder") { model.arcUngroup(folder) }
            browserUndo(); await tick()
            await roundTrip("delete folder (close its tabs)", "Delete Folder") { model.arcDeleteFolder(folder) }
        }

        func archive() async {
            await freshWindow(tabs: 5)
            await roundTrip("manual archive", "Archive Tabs") { model.archive([t(2), t(3), t(4)]) }
            browserUndo(); await tick()
            check(ids.dropFirst(2).allSatisfy { model.tab(id: $0) != nil }, "⌘Z brings archived tabs back")
        }

        func splitView() async {
            await freshWindow(tabs: 4)
            await roundTrip("split view", "Split View") { controller.splits.makeSplit(t(0), t(2)) }
            guard controller.splitsIfLoaded?.groups.first != nil else { check(false, "split exists"); return }
            await roundTrip("close split view", "Close Split View") { controller.splits.endSplit(controller.splits.groups[0]) }
        }

        func reopenFromRecord() async {
            let t = await freshWindow(tabs: 3)
            let tab = t[1]
            model.select(tab)
            controller.showSelectedTab()
            await waitForLoad(tab)
            _ = await js(tab.webView, "history.pushState({}, '', '#second'); return 1")
            await sleep(0.2)
            weak let oldWebView = tab.webView
            weak let oldTab: Tab? = tab
            check(oldWebView != nil, "the tab had a live web view")
            let id = tab.id
            model.close(tab)
            await sleep(0.5)
            check(oldWebView == nil, "closing frees the WKWebView (weak reference is nil)")
            browserUndo()
            await tick()
            guard let reopened = model.tab(id: id) else { check(false, "⌘Z reopened the closed tab"); return }
            check(reopened !== oldTab, "the reopened tab is a new Tab from its record")
            check(model.selectedTab === reopened, "the reopened tab is selected again")
            controller.showSelectedTab()
            await waitForLoad(reopened)
            check(reopened.webView != nil && reopened.webView !== oldWebView, "it has a fresh web view")
            let back = await js(reopened.webView, "return location.hash") as? String
            check(back == "#second" && reopened.canGoBack, "its back/forward history came back (\(back ?? "nil"), back \(reopened.canGoBack))")
        }

        func windows() async {
            await freshWindow(tabs: 2)
            let main = controller!
            // Move Tab to New Window.
            await roundTrip("move tab to new window", "Move Tab to Window", state: { "\(self.signature(main.model))\nwindows \(self.app.windows.count)" }) {
                TabGroupActions.moveTabToNewWindow(t(1), from: main)
            }
            controller = main
            browserUndo(); await tick()
            check(app.windows.count == 1 && main.model.tab(id: ids[1]) != nil, "undoing it brings the tab back and the emptied window goes")

            // Close Window.
            let other = BrowserModel(isPrivate: false)
            let second = app.openWindow(model: other)
            let a = other.newTab(url: page("W0"), select: true), b = other.newTab(url: page("W1"), select: false)
            await tick()
            let ids = Set([a.id, b.id])
            await waitForLoad(a)
            _ = await js(a.webView, "history.pushState({}, '', '#second'); return 1")
            await sleep(0.2)
            second.window?.close()
            await tick()
            let item = NSMenuItem(title: "Undo", action: #selector(BrowserWindow.undo(_:)), keyEquivalent: "z")
            _ = window.validateMenuItem(item)
            check(item.title == "Undo Close Window", "after closing a window, the other window offers “Undo Close Window” (\(item.title))")
            browserUndo()
            await tick()
            let reopened = app.windows.first { $0 !== main }
            check(reopened.map { Set($0.model.allTabs.map(\.id)) == ids } == true, "⌘Z reopens the window with its tabs (from records)")
            if let reopened, let tab = reopened.model.tab(id: a.id) {
                reopened.model.select(tab)
                reopened.showSelectedTab()
                await waitForLoad(tab)
                let hash = await js(tab.webView, "return location.hash") as? String
                check(hash == "#second" && tab.canGoBack, "its tabs keep their back/forward history (\(hash ?? "nil"), back \(tab.canGoBack))")
            }
            browserRedo()
            await tick()
            check(app.windows.count == 1, "⇧⌘Z closes it again")
            browserUndo()
            await tick()
            check(app.windows.count == 2, "and ⌘Z reopens it again")
            app.windows.first { $0 !== main }?.window?.close()
            await tick()

            // A tab strip window closing with its last tab (⌘W).
            if preset.hasTabStrip {
                let lone = BrowserModel(isPrivate: false)
                let third = app.openWindow(model: lone)
                let tab = lone.newTab(url: page("Lone"), select: true)
                await tick()
                third.closeTab(nil)
                await tick()
                check(!app.windows.contains { $0 === third }, "⌘W on the last tab closed its window")
                _ = window.validateMenuItem(item)
                check(item.title == "Undo Close Tab", "the other window offers “Undo Close Tab” (\(item.title))")
                browserUndo()
                await tick()
                let back = app.windows.first { $0 !== main }
                check(back?.model.allTabs.map(\.id) == [tab.id], "⌘Z reopens the window with that tab")
                back?.window?.close()
                await tick()
            }
            controller = main
        }

        func globalStores() async {
            await freshWindow(tabs: 2)
            let store = BookmarkStore.shared
            let one = URL(string: "https://one.example/")!, two = URL(string: "https://two.example/")!
            await roundTrip("add bookmark", "Add Bookmark", state: bookmarks) { store.add(url: one, title: "One") }
            store.add(url: two, title: "Two")
            store.addFolder(title: "Folder")
            await tick()
            guard let node = store.node(for: one), let folder = store.bar.children?.last(where: \.isFolder) else {
                check(false, "bookmarks exist"); return
            }
            await roundTrip("move bookmark", "Move Bookmark", state: bookmarks) { store.move(node, to: folder, index: 0) }
            await roundTrip("rename bookmark", "Edit Bookmark", state: bookmarks) { store.rename(node, title: "Uno", url: one) }
            await roundTrip("delete bookmark", "Delete Bookmark", state: bookmarks) { store.remove(node) }
            await roundTrip("delete folder", "Delete Folder", state: bookmarks) { store.remove(folder) }

            let list = ReadingList.shared
            list.add(url: URL(string: "https://read.example/a")!, title: "A")
            list.add(url: URL(string: "https://read.example/b")!, title: "B")
            await tick()
            let readingState = { list.items.map(\.title).joined(separator: ",") }
            if let first = list.items.last {
                await roundTrip("reading list remove", "Remove from Reading List", state: readingState) { list.remove(first.id) }
            }
        }

        func privateWindow() async {
            let main = await freshWindow(tabs: 2)
            _ = main
            let normal = controller!
            let privateModel = BrowserModel(isPrivate: true)
            let privateWindow = app.openWindow(model: privateModel)
            let tabs = (0..<3).map { privateModel.newTab(url: page("P\($0)"), select: $0 == 0) }
            await tick()
            privateModel.undo.resetForTesting()
            controller = privateWindow
            await roundTrip("private window: close tab", "Close Tab") { privateModel.close(tabs[1]) }
            check(normal.model.undo.undoStack.isEmpty, "a private window's actions stay on its own stack")
            privateWindow.window?.close()
            await tick()
            controller = normal
            check(center.undoTitle(in: normal.model) == nil, "closing a private window leaves nothing to undo (nothing of it is kept)")
        }

        func textEditing() async {
            await freshWindow(tabs: 3)
            model.close(t(2))
            await tick()
            let entries = model.undo.undoStack.count
            // Address bar: typing is undone, not the close.
            controller.chrome.focusAddressBar()
            await sleep(0.2)
            if let editor = window.firstResponder as? NSTextView {
                let start = editor.string
                editor.insertText("kite undo", replacementRange: editor.selectedRange())
                editor.breakUndoCoalescing()
                let typed = editor.string
                window.undo(nil)
                await tick()
                check(typed != start && editor.string != typed, "⌘Z in the address bar undoes typing (\(typed.debugDescription) → \(editor.string.debugDescription))")
                check(model.undo.undoStack.count == entries && model.tab(id: ids[2]) == nil, "…and not the closed tab")
            } else {
                check(false, "the address bar has a field editor (\(String(describing: window.firstResponder)))")
            }
            window.makeFirstResponder(nil)
            (window.firstResponder as? NSView)?.window?.endEditing(for: nil)

            // A page with a focused input: its own undo first.
            // The page watches document.activeElement (its own getter): Kite's check runs in its
            // isolated world, which the page's prototypes don't reach.
            let probe = "<script>const d=Object.getOwnPropertyDescriptor(Document.prototype,'activeElement');"
                + "Object.defineProperty(Document.prototype,'activeElement',{configurable:true,get(){window.__probed=(window.__probed||0)+1;return d.get.call(this)}});"
                + "addEventListener('blur',()=>{window.__blurred=(window.__blurred||0)+1},true)</script>"
            let tab = model.newTab(url: page("Form", body: "<input id=f autofocus><p>text</p>" + probe), select: true)
            controller.showSelectedTab()
            await waitForLoad(tab)
            guard let webView = tab.webView else { check(false, "form page loaded"); return }
            window.makeFirstResponder(webView)
            _ = await js(webView, "document.getElementById('f').focus(); return 1")
            await sleep(0.1)
            webView.insertText("hello")
            await sleep(0.2)
            let typed = await js(webView, "return document.getElementById('f').value") as? String
            let count = model.undo.undoStack.count
            window.undo(nil)
            await sleep(0.6)
            let after = await js(webView, "return document.getElementById('f').value") as? String
            check(typed == "hello" && after == "", "⌘Z with a page input focused undoes the page's typing (\(typed ?? "nil") → \(after ?? "nil"))")
            check(model.undo.undoStack.count == count && model.tab(id: ids[2]) == nil, "…and leaves the browser stack alone")
            // Focus out of the input: now ⌘Z (a real keystroke through the menu bar) is the browser's.
            _ = await js(webView, "document.activeElement.blur(); window.__probed = 0; window.__blurred = 0; return 1")
            await sleep(0.1)
            window.makeFirstResponder(webView)
            await pressCommandZ()
            await sleep(0.8)
            check(model.tab(id: ids[2]) != nil, "⌘Z on the page (nothing editable focused) reopens the closed tab")
            let seen = await js(webView, "return [window.__probed, window.__blurred, typeof window.__kiteUndo].join(',')") as? String
            check(seen == "0,0,undefined", "the page sees nothing of the focus check (\(seen ?? "nil"))")
        }

        /// A real ⌘Z keystroke into the test window (menu bar → Edit ▸ Undo).
        func pressCommandZ() async {
            kite?.testKeyWindow = window
            let make = { (type: NSEvent.EventType) in
                NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: self.window.windowNumber, context: nil, characters: "z",
                                 charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!
            }
            NSApp.postEvent(make(.keyDown), atStart: false)
            NSApp.postEvent(make(.keyUp), atStart: false)
            await sleep(0.3)
        }

        func agents() async {
            await freshWindow(tabs: 3)
            model.close(t(2))
            await tick()
            let count = model.undo.undoStack.count
            let tools = AgentTools()
            // The agent closes one of the user's tabs (asked to): not the user's action.
            let closed = await tools.call("close_tab", ["tab": tools.number(t(1))], client: "Claude Code")
            await tick()
            check(!closed.isError && model.tab(id: ids[1]) == nil, "the agent closed the user's tab")
            check(model.undo.undoStack.count == count, "an agent's action is not on the user's undo stack")
            // An agent pressing ⌘Z in a page (synthesized): never the user's browser undo.
            let page = t(0)
            model.select(page)
            controller.showSelectedTab()
            await waitForLoad(page)
            if let webView = page.webView, let key = AgentInput.parse("cmd+z", modifiers: []) {
                kite?.testKeyWindow = window
                window.makeFirstResponder(webView)
                let blocked = center.blockedAgentUndos
                AgentInput.press(webView, key)
                await sleep(0.8)
                check(center.blockedAgentUndos == blocked, "the agent's ⌘Z, handed back by the page, never reaches the menu bar")
                check(model.undo.undoStack.count == count && model.tab(id: ids[2]) == nil,
                      "an agent's synthesized ⌘Z doesn't undo the user's actions")
                // The same through the event queue, then the user's own keystroke, which does undo.
                if let event = AgentInput.lastSynthesizedKeyDown {
                    window.makeFirstResponder(nil)
                    kite?.testKeyWindow = window
                    NSApp.postEvent(event, atStart: false)
                    await sleep(0.4)
                    check(model.undo.undoStack.count == count && model.tab(id: ids[2]) == nil,
                          "the agent's ⌘Z through the menu bar is refused")
                    await pressCommandZ()
                    await sleep(0.2)
                    check(model.tab(id: ids[2]) != nil, "the same keystroke from the user undoes (reopens the closed tab)")
                }
                // Other menu shortcuts an agent presses in a page (⌘W, ⌘Q, ⌘T) don't reach the menu bar either.
                window.makeFirstResponder(webView)
                let tabsBefore = model.allTabs.count
                for combo in ["cmd+w", "cmd+t", "cmd+q"] {
                    if let key = AgentInput.parse(combo, modifiers: []) { AgentInput.press(webView, key) }
                }
                await sleep(0.8)
                check(model.allTabs.count == tabsBefore && window.isVisible,
                      "an agent's ⌘W / ⌘T / ⌘Q in a page never closes, opens or quits anything (\(tabsBefore) → \(model.allTabs.count))")
            } else {
                check(false, "agent key input available")
            }
        }

        func limit() async {
            await freshWindow(tabs: 1)
            for index in 0..<60 {
                t(0).setMuted(index % 2 == 0)
                await sleep(0.01)
            }
            await tick()
            check(model.undo.undoStack.count == UndoCenter.limit, "the stack keeps the last \(UndoCenter.limit) actions (\(model.undo.undoStack.count))")
        }
    }
}
#endif
