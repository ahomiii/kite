#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of split view (UI/Shared/SplitView.swift, SplitLayout.swift) on the real
/// window, in either layout: splits of two to four tabs, the layouts, moving, swapping and
/// closing panes, taking a pane out, unsplitting, drop targets, dividers, undo, the session
/// record (a window restored from it shows the same splits) and ⌥-click on a link, which opens
/// it in a new pane that takes over the page the Preloader loaded for the hovered link.
///
/// Run invisibly (own data dir; pages from a loopback server):
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -interface arc -KiteSplitSelfTest YES
/// `-KiteSplitShots <dir>` also writes PNGs (rendered in process, the panes' pages from their
/// snapshots): the Vertical sidebar's split row, a 2-pane split, a 4-pane grid and a pane
/// being moved. Prints "SPLIT SELFTEST: n passed, m failed" and quits.
@MainActor
enum SplitSelfTest {
    private static var started = false

    static func runIfRequested(_ controller: BrowserWindowController) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSplitSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        let defaults = UserDefaults.standard
        let keys = [PerformanceMode.defaultsKey, SplitManager.optionClickKey, ArcSidebarColor.key, "arcSidebarOnRight"]
            + Predict.Counter.allCases.map(\.key)
        let saved = keys.map { defaults.object(forKey: $0) }
        let runner = Runner(controller)
        let finish = { (reason: String?) in
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let reason { runner.check(false, reason) }
            print("SPLIT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 150) { MainActor.assumeIsolated { finish("timed out") } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Task { @MainActor in
                await runner.run()
                finish(nil)
            }
        }
    }

    @MainActor private final class Runner {
        let controller: BrowserWindowController
        var passed = 0, failed = 0
        var server: SelfTestHTTPServer?
        var port: UInt16 = 0
        init(_ controller: BrowserWindowController) { self.controller = controller }

        var model: BrowserModel { controller.model }
        var splits: SplitManager { controller.splits }
        var app: AppDelegate? { NSApp.delegate as? AppDelegate }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String) { check(condition, condition ? name : name + " (" + detail() + ")") }
        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        func layout() {
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            splits.view.layoutSubtreeIfNeeded()
        }

        func names(_ tabs: [Tab]?) -> String { (tabs ?? []).map { $0.displayTitle }.joined(separator: ",") }

        /// Every pane of the split on screen shows its own page.
        func panesShown(_ label: String) {
            layout()
            guard let group = splits.visible else { check(false, "\(label): split on screen"); return }
            let shown = group.tabs.allSatisfy { tab in
                guard let pane = splits.view.pane(for: tab), let page = tab.webView else { return false }
                return page.superview === pane && !pane.frame.isEmpty
            }
            check(shown && controller.webContainer.pageView === splits.view, "\(label): every pane shows its page")
        }

        func run() async {
            server = try? SelfTestHTTPServer(route: Self.route)
            if let server { port = await server.start() }
            defer { server?.stop() }
            guard port != 0 else { check(false, "test server"); return }
            // http pages load hidden only for a host in history: the fixture's host is.
            HistoryStore.shared.recordVisit(url: url("/seed"), title: "seed")
            let tabs = ["A", "B", "C", "D", "E"].map { model.newTab(url: url("/" + $0), select: false) }
            model.select(tabs[0])
            await sleep(0.5)
            let (a, b, c, d, e) = (tabs[0], tabs[1], tabs[2], tabs[3], tabs[4])

            // 1. Two tabs side by side.
            splits.makeSplit(a, b, focus: b)
            check(splits.visible?.tabs == [a, b] && model.selectedTab === b, "two tabs split, the second focused")
            check(splits.visible?.layout == .columns && splits.visible?.root.axis == .row, "side by side by default")
            panesShown("2 panes")
            let frames = splits.view.paneFrames
            check(frames.count == 2 && frames[0].maxX < frames[1].minX && frames[0].minY == frames[1].minY, "panes in a row")
            check(splits.view.pane(for: b)?.isFocused == true && splits.view.pane(for: a)?.isFocused == false, "the focused pane is marked")

            // 2. Dividers resize; a double-click evens them out.
            if let divider = splits.view.visibleDividers.first, let window = controller.window {
                let target = splits.view.convert(NSPoint(x: splits.view.bounds.width * 0.3, y: splits.view.bounds.midY), to: nil)
                divider.onDrag?(target)
                layout()
                let f = splits.view.paneFrames
                check(f.count == 2 && f[0].width < f[1].width * 0.6, "dragging the gutter resizes the panes")
                divider.onReset?()
                layout()
                let g = splits.view.paneFrames
                check(g.count == 2 && abs(g[0].width - g[1].width) <= 1, "double-click evens them out")
                _ = window
            } else {
                check(false, "a gutter between the panes")
            }

            // 3. Up to four panes; a fifth is refused.
            check(splits.add(c, to: splits.visible!, beside: b, edge: .bottom), "a third tab joins below a pane")
            check(splits.visible?.tabs == [a, b, c] && model.selectedTab === c, "three panes, the new one focused")
            layout()
            if let pb = splits.view.pane(for: b)?.frame, let pc = splits.view.pane(for: c)?.frame {
                check(abs(pb.minX - pc.minX) < 1 && pc.minY > pb.maxY, "…stacked under the pane it joined")
            }
            check(splits.add(d, to: splits.visible!, beside: a, edge: .right), "a fourth tab joins")
            check(!splits.add(e, to: splits.visible!, beside: a, edge: .right) && splits.group(for: e) == nil, "a fifth is refused")
            panesShown("4 panes")

            // 4. Layouts.
            let group = splits.visible!
            splits.arrange(group, .grid)
            layout()
            let grid = group.tabs.compactMap { splits.view.pane(for: $0)?.frame }
            let xs = Set(grid.map { Int($0.minX) }), ys = Set(grid.map { Int($0.minY) })
            check(group.layout == .grid && grid.count == 4 && xs.count == 2 && ys.count == 2, "grid: two by two")
            await shot("grid-4")
            splits.arrange(group, .rows)
            layout()
            let rows = group.tabs.compactMap { splits.view.pane(for: $0)?.frame }
            check(Set(rows.map { Int($0.minX) }).count == 1 && Set(rows.map { Int($0.minY) }).count == 4, "stacked: one above the other")
            splits.arrange(group, .columns)
            layout()
            let columns = group.tabs.compactMap { splits.view.pane(for: $0)?.frame }
            check(Set(columns.map { Int($0.minY) }).count == 1 && Set(columns.map { Int($0.minX) }).count == 4, "side by side: four columns")

            // 5. Rearranging: move a pane, swap two.
            let before = group.tabs
            splits.movePane(before[0], beside: before[3], edge: .right)
            check(group.tabs.last === before[0] && group.layout == nil, "a pane moves to another pane's edge")
            splits.swapPanes(before[1], before[2])
            check(group.tabs.firstIndex(of: before[1])! > group.tabs.firstIndex(of: before[2])!, "two panes trade places")
            layout()
            check(splits.dropTarget(for: before[1], at: center(of: before[2]), in: splits.view, area: splits.view.bounds) == .swap(before[2]),
                  "a pane's handle over another pane's middle trades places")
            if let pane = splits.view.pane(for: before[2])?.frame {
                let edge = NSPoint(x: pane.maxX - 4, y: pane.midY)
                check(splits.dropTarget(for: before[1], at: edge, in: splits.view, area: splits.view.bounds) == .pane(before[2], .right),
                      "…over its edge goes beside it")
            }
            check(splits.dropTarget(for: e, at: center(of: before[2]), in: splits.view, area: splits.view.bounds) == nil,
                  "a full split takes no other tab")
            splits.view.showHandle(on: before[2])
            check(splits.view.isHandleShown, "the pane under the pointer shows its handle")
            splits.view.setDragTarget(.pane(before[2], .left))
            await sleep(0.5)
            await shot("moving-pane")
            splits.view.setDragTarget(nil)

            // 6. The sidebar (Vertical): one row holding every pane.
            if let arc = controller.chrome as? ArcChrome {
                arc.sidebar.currentSpace?.reload()
                arc.root.layoutSubtreeIfNeeded()
                let row = arc.sidebar.currentSpace?.splitRow(for: a)
                check(row != nil && group.tabs.allSatisfy { arc.sidebar.currentSpace?.row(for: $0)?.isHidden ?? true },
                      "the split is one sidebar row")
                check(row?.pillFrames.count == 4, "…with a pill per pane")
            }

            // 6b. The tab strip (Horizontal): the split's tabs share one band.
            if let brave = controller.chrome as? BraveChrome {
                brave.strip.layoutTabs(animated: false)
                check(brave.strip.splitBandFrame(group.id).map { $0.width > 0 } == true, "the split's tabs share one band in the tab strip")
            }

            // 7. Closing a pane gives its room to the others; a pane can leave; unsplit.
            model.select(c)
            splits.closeKeepingPartner(c)
            await sleep(0.1)
            check(!model.allTabs.contains(c) && group.count == 3 && splits.visible === group, "closing a pane keeps the others split")
            check(group.contains(model.selectedTab ?? e), "…and a neighbor takes the focus")
            panesShown("after closing a pane")
            let leaving = group.tabs[0]
            splits.drop(leaving, on: .detach)
            check(splits.group(for: leaving) == nil && model.allTabs.contains(leaving) && group.count == 2,
                  "a pane taken out of the split stays open on its own")
            check(!leaving.keepAlive, "…and is no longer kept alive")
            let pair = group.tabs
            splits.endSplit(group)
            check(splits.groups.isEmpty && pair.allSatisfy { !$0.keepAlive }, "unsplit ends it")
            check(controller.webContainer.pageView === model.selectedTab?.webView, "a single page again")

            // 8. A sidebar drop on the page: edge zones.
            model.select(a)
            layout()
            let area = controller.webContainer.bounds
            let bottom = NSPoint(x: area.midX, y: area.maxY - 10)
            let target = splits.dropTarget(for: b, at: bottom, in: controller.webContainer, area: area)
            check(target == .page(controller.webContainer.isFlipped ? .bottom : .top), "an edge of the page previews a pane there")
            check(splits.drop(b, on: .page(.bottom)) && splits.visible?.root.axis == .column && splits.visible?.tabs == [a, b],
                  "dropped on the bottom edge: stacked under the page")
            splits.endAll()

            // 9. Undo brings a closed pane's split back.
            splits.split([a, b, d], layout: .grid)
            await sleep(0.3)
            splits.closeKeepingPartner(d)
            await sleep(0.3)
            UndoCenter.shared.undo(in: model)
            await sleep(0.3)
            let reopened = model.allTabs.first { $0.id == d.id }
            check(reopened != nil && splits.group(for: a)?.count == 3, "undo brings the closed pane back into its split")
            splits.endAll()
            let d2 = reopened ?? d

            // 10. Session: the window's record keeps its splits; a restored window shows them.
            splits.split([a, b, d2], layout: .grid, focus: b)
            if let g = splits.visible, g.root.children.count == 2 { g.root.children[0].size = 0.62; g.root.children[1].size = 0.38 }
            splits.sizesChanged()
            let record = model.record
            check(record.splits?.count == 1, "the session record holds the split")
            let decoded = (try? PropertyListEncoder().encode(record)).flatMap { try? PropertyListDecoder().decode(WindowRecord.self, from: $0) }
            check(decoded?.splits == record.splits, "…and survives encoding")
            if let decoded, let app {
                let restored = app.openWindow(model: BrowserModel(record: decoded))
                await sleep(0.4)
                let group = restored.splitsIfLoaded?.groups.first
                check(group?.tabs.map(\.id) == [a, b, d2].map(\.id) && group?.record == record.splits?.first,
                      "a restored window shows the same split, sizes and all")
                if group?.record != record.splits?.first { print("  note restored \(String(describing: group?.record))\n  note saved \(String(describing: record.splits?.first))") }
                check(restored.splitsIfLoaded?.visible != nil && restored.webContainer.pageView === restored.splitsIfLoaded?.view,
                      "…on screen with its focused pane")
                restored.window?.close()
                await sleep(0.2)
            }
            check(SplitGroup(record: SplitRecord(layout: nil, root: SplitNodeRecord(tab: nil, axis: "row", size: 1, children: [
                SplitNodeRecord(tab: a.id, axis: nil, size: 1, children: nil),
                SplitNodeRecord(tab: UUID(), axis: nil, size: 1, children: nil)])), lookup: { self.model.tab(id: $0) }) == nil,
                  "a saved split whose tabs are gone is dropped")
            splits.endAll()

            // 11. As in Ardia: the sidebar's colors, dragging the row and its pills, waking every pane.
            await sidebarFollowsPaneAlongIt()
            await dropsOntoATab()
            await splitsInGroups()
            await dropsOntoThePage()
            await dragsTheWholeSplit()
            await stripKeepsSplitTogether()
            await dragsPillsAlongTheRow()
            await hoverWakesEveryPane()

            // 12. ⌥-click on a link: a new pane, taking over the page loaded for the hovered link.
            await optionClick()

            // 13. Shots of the sidebar row and the panes.
            if LaunchArguments.string("KiteSplitShots") != nil { await shots(a, b, model.tab(id: d.id) ?? e) }
        }

        // MARK: As in Ardia

        var arc: ArcChrome? { controller.chrome as? ArcChrome }
        var spaceView: ArcSpaceView? { arc?.sidebar.currentSpace }

        func setSidebar(color: ArcSidebarColor? = nil, onRight: Bool? = nil) {
            if let color { Preferences.shared.arcSidebarColor = color }
            if let onRight { Preferences.shared.arcSidebarOnRight = onRight }
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            layout()
        }

        func loaded(_ tabs: [Tab]) async -> Bool {
            await until(8) { tabs.allSatisfy { $0.webView != nil && !$0.isLoading && $0.hasBeenPresented } }
        }

        /// 11a. With two pages side by side, the sidebar takes the colors of the one next to it, not
        /// of the focused one; on the right, of the rightmost; stacked, of the top one.
        func sidebarFollowsPaneAlongIt() async {
            splits.endAll()
            let (k, l, m, n) = (model.newTab(url: url("/K"), select: false), model.newTab(url: url("/L"), select: false),
                                model.newTab(url: url("/A"), select: false), model.newTab(url: url("/B"), select: false))
            defer { for tab in [k, l, m, n] where model.contains(tab) { model.close(tab) } }
            let columns = SplitGroup(tabs: [k, l]), rows = SplitGroup(tabs: [k, l], layout: .rows)
            check(columns.pane(along: .leading) === k && columns.pane(along: .trailing) === l,
                  "side by side: the left pane is along a left sidebar, the right pane along a right one")
            check(rows.pane(along: .leading) === k && rows.pane(along: .trailing) === k, "stacked: the top pane, on either side")
            let three = SplitGroup(tabs: [k, l, m], layout: .grid), four = SplitGroup(tabs: [k, l, m, n], layout: .grid)
            check(three.pane(along: .leading) === k && three.pane(along: .trailing) === m, "grid of three: top left on the left, the lone right column on the right")
            check(four.pane(along: .leading) === k && four.pane(along: .trailing) === m, "grid of four: the top pane of the column beside the sidebar")
            check(k.id != l.id && columns.pane(along: .top) === k, "along the top: the top-left pane")
            guard let arc else { return }
            let before = (Preferences.shared.arcSidebarColor, Preferences.shared.arcSidebarOnRight)
            defer { setSidebar(color: before.0, onRight: before.1) }
            setSidebar(color: .page, onRight: false)
            model.select(l)
            model.select(k)
            splits.makeSplit(k, l, focus: k)
            guard let group = splits.group(for: k), await loaded([k, l]) else { check(false, "the dark and the pink page load"); return }
            check(arc.inkTab === k, "the sidebar follows the left pane")
            check(await until(4) { arc.pageInk.isActive && !arc.pageInk.rows.isEmpty && arc.pageInk.read.isDark },
                  "…and takes its dark colors")
            model.select(l)
            await sleep(0.6)
            check(arc.inkTab === k && arc.pageInk.read.isDark && arc.palette.isDark,
                  "focusing the pink right pane keeps the left pane's colors")
            model.select(k)
            await sleep(0.3)
            check(arc.pageInk.read.isDark, "…and focusing the left one again changes nothing")
            splits.reorder(l, to: 0)
            check(await until(4) { arc.inkTab === l && arc.pageInk.isActive && !arc.pageInk.read.isDark },
                  "panes trade places: the sidebar takes the new left pane's colors")
            setSidebar(onRight: true)
            check(await until(4) { arc.inkTab === k && arc.pageInk.read.isDark }, "sidebar on the right: the rightmost pane's colors")
            model.select(l)
            await sleep(0.4)
            check(arc.inkTab === k && arc.pageInk.read.isDark, "…whichever pane is focused")
            setSidebar(onRight: false)
            splits.arrange(group, .rows)
            check(await until(4) { arc.inkTab === group.tabs.first && arc.pageInk.read.isDark == (group.tabs.first === k) },
                  "stacked: the top pane's colors")
            // The flat chrome (no page colors) goes by the same pane: light or dark.
            splits.arrange(group, .columns)
            if group.tabs.first !== k { splits.reorder(k, to: 0) }
            setSidebar(color: .neutral)
            model.select(l)
            let toned = await until(4) { arc.inkTab === k && arc.pageTone.isDark == true }
            check(toned, "plain sidebar: the dark left pane makes it dark while the light right pane is focused")
            if !toned {
                print("  note inkTab \(arc.inkTab?.url?.path ?? "nil") tone \(String(describing: arc.pageTone.isDark)) samples \(arc.pageTone.sampleCount) ink on \(arc.pageInk.isOn)")
            }
            splits.endAll()
        }

        /// The tabs of the current space's Today list among `tabs`, in list order.
        func todayOrder(_ tabs: [Tab]) -> [Tab] { model.currentSpace.tabs.filter { tab in tabs.contains { $0 === tab } } }

        /// Every split in this space whose panes share a list shows as one row, with a pill per pane
        /// in reading order, and none of its panes on a row of its own.
        func oneRow(_ label: String) {
            layout()
            guard let view = spaceView else { return }
            for group in splits.groups where group.tabs.allSatisfy({ model.space(of: $0) === model.currentSpace }) {
                let row = view.splitRow(for: group.tabs[0])
                let shown = row.map { !$0.isHidden && !$0.frame.isEmpty } ?? false
                let alone = group.tabs.filter { view.row(for: $0).map { !$0.isHidden } ?? false }
                let pills = row?.testPillTabs.elementsEqual(group.tabs, by: { $0 === $1 }) ?? false
                check(shown && alone.isEmpty && pills, "\(label): the split is one row in the sidebar, as in the page")
            }
        }

        /// A point in sidebar coordinates at `fraction` of a row's height.
        func point(in row: NSView?, _ fraction: CGFloat) -> NSPoint {
            guard let row, let sidebar = arc?.sidebar else { return .zero }
            return sidebar.convert(NSPoint(x: row.frame.midX, y: row.frame.minY + row.frame.height * fraction), from: row.superview)
        }

        /// A drag of a split by its row: the row leaves the list, the pointer goes to `target()`
        /// (on the drag-time layout), drop, the drag ends.
        @discardableResult
        func dragSplit(_ group: SplitGroup, to target: () -> NSPoint) -> ArcDropTarget? {
            guard let arc, let view = spaceView else { return nil }
            arc.splitDragBegan(group)
            layout()
            let gone = group.tabs.allSatisfy { view.row(for: $0)?.isHidden ?? true } && (view.splitRow(for: group.tabs[0]).map(\.isHidden) ?? true)
            check(gone, "picked up by its row: the whole split leaves the list")
            let at = target()
            let dropTarget = arc.sidebar.splitDropTarget(at: at)
            arc.sidebar.showGap(dropTarget)
            layout()
            arc.sidebar.performSplitDrop(group, at: at)
            arc.dragEnded()
            layout()
            return dropTarget
        }

        /// 11a. A tab dropped onto the middle of another's row opens both side by side; onto a split's row
        /// it joins that split; the rows' edges still reorder. The current tab's menu offers a split too.
        func dropsOntoATab() async {
            guard let arc, let sidebar = self.arc?.sidebar, spaceView != nil else { return }
            splits.endAll()
            let space = model.currentSpace
            let mine = ["/A", "/B", "/C", "/D", "/E"].map { model.newTab(url: url($0), select: false) }
            let (a, b, c, d, e) = (mine[0], mine[1], mine[2], mine[3], mine[4])
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            space.tabs = mine + space.tabs.filter { tab in !mine.contains { $0 === tab } }
            model.structureDidChange()
            model.select(a)
            layout()
            let items = arc.contextMenu(for: a).items
            check(items.contains { $0.title == "Open in Split View" && $0.isEnabled && !$0.isHidden }, "the current tab's menu has Open in Split View")
            if let item = items.first(where: { $0.title == "Open in Split View" }), let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
                await sleep(0.2)
                check(arc.isCommandBarOpen, "…which asks for the page to show beside it")
                arc.dismissCommandBar(restoreFocus: false)
            }

            /// The pointer goes to `path` (rows and heights) as in a real drag, then lets go.
            func drag(_ tab: Tab, _ path: [(NSView?, CGFloat)]) -> ArcDropTarget? {
                arc.dragBegan(tab)
                layout()
                var target: ArcDropTarget?, at = NSPoint.zero
                for (row, fraction) in path {
                    at = point(in: row, fraction)
                    target = sidebar.dropTarget(at: at, dragging: tab)
                    sidebar.showGap(target)
                    layout()
                    if sidebar.dropTarget(at: at, dragging: tab) != target { check(false, "the target holds while the pointer rests") }
                }
                if case .tab = target { check(spaceView?.testSplitTarget != nil, "the row under the pointer shows the split") }
                sidebar.performDrop(tab: tab, url: nil, at: at)
                arc.dragEnded()
                layout()
                check(spaceView?.testSplitTarget == nil, "the mark goes with the drag")
                return target
            }
            // Down past the first edge of the row, onto its middle.
            let onto = drag(a, [(spaceView?.row(for: b), 0.1), (spaceView?.row(for: b), 0.5)])
            check(onto == .tab(b.id), "over the middle of a tab's row: onto that tab (\(String(describing: onto)))")
            check(splits.group(for: a)?.tabs == [b, a] && model.selectedTab === a && splits.visible != nil,
                  "dropped onto a tab: both are on screen side by side")
            oneRow("dropped onto a tab")
            // Up from below, onto the split.
            let join = drag(c, [(spaceView?.splitRow(for: a), 0.9), (spaceView?.splitRow(for: a), 0.5)])
            check(join == .tab(a.id) && splits.group(for: c)?.tabs == [b, a, c], "dropped onto a split: it joins as the last pane")
            oneRow("joined by a drop")
            let edge = drag(e, [(spaceView?.row(for: d), 0.1)])
            check(edge == .today(3) && splits.group(for: e) == nil && todayOrder(mine) == [b, a, c, e, d], "a row's edge still reorders")
            // Pinned rows too.
            splits.endAll()
            arc.move(d, to: .pinned(0))
            arc.move(e, to: .pinned(1))
            layout()
            let pinned = drag(d, [(spaceView?.row(for: e), 0.1), (spaceView?.row(for: e), 0.5)])
            check(pinned == .tab(e.id) && splits.group(for: d)?.tabs == [e, d], "a pinned tab dropped onto another pinned one (\(String(describing: pinned)))")
            splits.endAll()
            // A link finds its place in the list instead.
            if case .tab = sidebar.dropTarget(at: point(in: spaceView?.row(for: a), 0.5)) { check(false, "a link never lands on a tab") }
            await sleep(0.1)
        }

        /// 11a'. Tabs in tab groups: the split goes where the tab dropped on is, the group keeps its other tabs, and a
        /// split never stands in two groups.
        func splitsInGroups() async {
            guard let arc, let sidebar = self.arc?.sidebar, spaceView != nil else { return }
            splits.endAll()
            let space = model.currentSpace
            let mine = ["/G1", "/G2", "/G3", "/G4", "/G5", "/H1", "/H2", "/H3", "/L1", "/L2"].map { model.newTab(url: url($0), select: false) }
            let g = Array(mine[0..<5]), h = Array(mine[5..<8]), l1 = mine[8], l2 = mine[9]
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            // As in the user's list: loose tabs above, then two groups.
            space.tabs = [l1, l2] + g + h + space.tabs.filter { tab in !mine.contains { $0 === tab } }
            model.structureDidChange()
            let first = model.createGroup(with: g, title: "Essentials"), second = model.createGroup(with: h, title: "dev")
            model.select(l1)
            layout()
            func members(_ group: TabGroup) -> String { names(model.tabs(in: group)) }
            func drop(_ tab: Tab, onto other: Tab) {
                arc.dragBegan(tab)
                layout()
                for fraction in [0.1, 0.5] {
                    sidebar.showGap(sidebar.dropTarget(at: point(in: spaceView?.row(for: other), fraction), dragging: tab))
                    layout()
                }
                sidebar.performDrop(tab: tab, url: nil, at: point(in: spaceView?.row(for: other), 0.5))
                arc.dragEnded()
                layout()
            }
            // A loose tab from above onto one inside the group.
            drop(l1, onto: g[2])
            check(splits.group(for: l1)?.tabs == [g[2], l1] && model.tabs(in: first) == [g[0], g[1], g[2], l1, g[3], g[4]],
                  "a tab dropped onto one in a group: the group keeps every tab and takes the split in", members(first))
            check(model.tabs(in: second) == h, "…and the other group is as it was", members(second))
            oneRow("split in a group")
            // From another group, below.
            drop(h[1], onto: g[0])
            check(model.tabs(in: first) == [g[0], h[1], g[1], g[2], l1, g[3], g[4]] && model.tabs(in: second) == [h[0], h[2]],
                  "a tab from another group too", members(first) + " | " + members(second))
            splits.endAll()
            // Two tabs of one group, and a grouped tab onto a loose one.
            drop(g[4], onto: g[1])
            check(model.tabs(in: first) == [g[0], h[1], g[1], g[4], g[2], l1, g[3]], "two tabs of one group", members(first))
            drop(g[3], onto: l2)
            check(g[3].groupID == nil && model.tabs(in: first).count == 6 && splits.group(for: g[3])?.tabs == [l2, g[3]],
                  "a grouped tab dropped onto a loose one leaves its group, which keeps the others", members(first))
            oneRow("split of a loose tab")
            // One pane put into a group by itself (its menu): the other goes along.
            model.add(l2, to: second)
            layout()
            check(g[3].groupID == second.id && l2.groupID == second.id && splits.group(for: l2) != nil, "a split's pane moved into a group takes the other along",
                  members(second))
            oneRow("moved by a menu")
            await sleep(0.1)
        }

        /// 11a''. A tab dragged from the sidebar to a side of the page opens beside the page that was in front, though
        /// pressing its row made it the current one.
        func dropsOntoThePage() async {
            guard let arc, spaceView != nil else { return }
            splits.endAll()
            let mine = ["/P", "/Q", "/R"].map { model.newTab(url: url($0), select: false) }
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            let (p, q, r) = (mine[0], mine[1], mine[2])
            /// Press on `tab`'s row, drag over the page to `fraction` of its width, let go there (or go back).
            func drag(_ tab: Tab, to fraction: CGFloat, letGo: Bool = true) -> SplitDropTarget? {
                arc.tabBeforePress = model.selectedTab === tab ? nil : model.selectedTab
                arc.select(tab)
                arc.dragBegan(tab)
                layout()
                guard let zone = arc.activeDropZone else { arc.dragEnded(); return nil }
                zone.setPointerInside(true)
                layout()
                let at = NSPoint(x: zone.bounds.width * fraction, y: zone.bounds.midY), target = zone.target(at: at, dragging: tab)
                if letGo { zone.drop(tab, at: at) } else { zone.setPointerInside(false) }
                arc.dragEnded()
                layout()
                return target
            }
            model.select(q); model.select(p)
            layout()
            check(drag(q, to: 0.9) == .page(.right) && splits.group(for: q)?.tabs == [p, q] && model.selectedTab === q,
                  "dragged to the right side: split with the page that was in front, on the right")
            panesShown("dropped on the right")
            oneRow("dropped on the page")
            splits.endAll()
            model.select(p)
            check(drag(r, to: 0.1) == .page(.left) && splits.group(for: r)?.tabs == [r, p], "dragged to the left side: on the left")
            splits.endAll()
            model.select(p)
            check(drag(q, to: 0.9, letGo: false) != nil && splits.groups.isEmpty && model.selectedTab === q, "back in the sidebar nothing is split, the pressed tab stays in front")
            // The tab already in front: with the one used last.
            check(drag(q, to: 0.9) == .page(.right) && splits.group(for: q)?.tabs == [p, q], "the current tab dragged to a side opens beside the last used one")
            splits.endAll()
        }

        /// 11b. The split row dragged moves both tabs as one: in the list, into and out of a group,
        /// Pinned and a folder, to another space; never into the favorites. One undo step each.
        func dragsTheWholeSplit() async {
            guard let arc, spaceView != nil else { return }
            splits.endAll()
            let space = model.currentSpace
            let (p, q) = (model.newTab(url: url("/A"), select: false), model.newTab(url: url("/B"), select: false))
            let others = ["/C", "/D", "/E"].map { model.newTab(url: url($0), select: false) }
            let mine = [p, q] + others
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            space.tabs = mine + space.tabs.filter { tab in !mine.contains { $0 === tab } }
            model.structureDidChange()
            splits.makeSplit(p, q, focus: p)
            guard let group = splits.group(for: p) else { check(false, "a split to drag"); return }
            oneRow("a new split")
            await sleep(0.1)

            // In the list: after the last tab.
            let target = dragSplit(group) { point(in: spaceView?.row(for: others[2]), 0.9) }
            check(target == .today(3), "the row over the lower half of the last tab: after it (\(String(describing: target)))")
            check(todayOrder(mine) == others + [p, q] && splits.group(for: p) === group && group.tabs == [p, q],
                  "dropped: both tabs moved together and the page stays split")
            oneRow("moved in the list")
            await sleep(0.1)
            check(UndoCenter.shared.undoTitle(in: model) == "Undo Move Split View", "the move is one undo step")
            UndoCenter.shared.undo(in: model)
            await sleep(0.2)
            check(todayOrder(mine) == [p, q] + others && splits.group(for: p)?.tabs == [p, q], "undo puts the split back where it was")
            oneRow("after undo")

            // Into a group, between its two tabs, and out of it again.
            let tabGroup = model.createGroup(with: [others[0], others[1]])
            layout()
            await sleep(0.1)
            let intoGroup = dragSplit(splits.group(for: p)!) { point(in: spaceView?.row(for: others[1]), 0.2) }
            check(intoGroup == .group(tabGroup.id, 1), "over the group's second tab: into the group before it (\(String(describing: intoGroup)))")
            check(p.groupID == tabGroup.id && q.groupID == tabGroup.id && todayOrder(mine) == [others[0], p, q, others[1], others[2]],
                  "both tabs joined the group together")
            oneRow("in a group")
            check(spaceView?.dropTarget(at: (spaceView?.splitRow(for: p)).map { spaceView!.convert(point(in: $0, 0.8), from: arc.sidebar) } ?? .zero)
                  == .group(tabGroup.id, 3), "a tab dropped under the split's row in the group lands after both its panes")
            arc.moveSplit(splits.group(for: p)!, to: .today(0))
            check(p.groupID == nil && q.groupID == nil && todayOrder(mine).prefix(2).elementsEqual([p, q], by: ===), "…and out of the group again")
            oneRow("out of the group")

            // Pinned, then a folder.
            check(arc.moveSplit(splits.group(for: p)!, to: .pinned(0)), "the split can be pinned")
            check(p.kind == .pinned && q.kind == .pinned && space.pinnedItems().prefix(2).compactMap(\.tab).elementsEqual([p, q], by: ===)
                  && splits.group(for: p)?.tabs == [p, q], "pinned together, still split")
            oneRow("pinned")
            if let row = spaceView?.splitRow(for: p), let divider = spaceView?.testDividerFrame {
                check(row.frame.maxY < divider.minY + 14, "…its row in the Pinned section")
            }
            let folder = model.arcNewFolder(named: "Trips")
            check(arc.moveSplit(splits.group(for: p)!, to: .folder(folder.id, 0)), "the split can go into a folder")
            check(p.folderID == folder.id && q.folderID == folder.id && space.children(of: folder).elementsEqual([p, q], by: ===),
                  "both tabs are in the folder, still split")
            oneRow("in a folder")
            if let row = spaceView?.splitRow(for: p), let view = spaceView {
                check(view.dropTarget(at: view.convert(point(in: row, 0.65), from: arc.sidebar)) == .folder(folder.id, 2),
                      "a tab dropped under the split's row in the folder lands after both its panes")
            }
            // Back to Today by dragging.
            let back = dragSplit(splits.group(for: p)!) { point(in: spaceView?.row(for: others[2]), 0.9) }
            check(back.map { if case .today = $0 { return true } else { return false } } == true && p.kind == .normal && q.kind == .normal
                  && splits.group(for: p)?.tabs == [p, q], "dragged back under the divider: Today tabs again, still split")
            oneRow("back in Today")
            if space.children(of: folder).isEmpty { model.arcDeleteFolder(folder) }

            // Never among the favorites.
            check(!arc.moveSplit(splits.group(for: p)!, to: .favorites(0)), "a split can't become favorites")
            var favoritesPoint: NSPoint?
            for y in stride(from: CGFloat(0), to: 260, by: 4) {
                let at = NSPoint(x: arc.sidebar.bounds.midX, y: y)
                if case .favorites? = arc.sidebar.dropTarget(at: at) { favoritesPoint = at; break }
            }
            if let favoritesPoint { check(arc.sidebar.splitDropTarget(at: favoritesPoint) == nil, "…nor be dropped there") }

            // Another space, through its icon in the bottom bar.
            let home = model.currentSpaceIndex
            if model.spaces.count < 2 { model.addSpace(name: "Trips", icon: "", color: .gray); model.selectSpace(at: home) }
            let other = model.spaces.indices.first { $0 != home } ?? 0
            layout()
            let bar = arc.sidebar.bottomBar
            check(bar.performDrop(split: splits.group(for: p)!, at: bar.convert(bar.testCenterOfSpace(other), to: bar)),
                  "dropped on another space's icon")
            check(model.spaces[other].tabs.prefix(2).elementsEqual([p, q], by: ===) && splits.group(for: p)?.tabs == [p, q],
                  "both tabs moved to that space, still split")
            await sleep(0.1)
            UndoCenter.shared.undo(in: model)
            await sleep(0.2)
            check(model.space(of: p) === space && model.space(of: q) === space && splits.group(for: p)?.tabs == [p, q],
                  "undo brings the split back")
            oneRow("after the space move's undo")
        }

        /// 11b'. Horizontal: a split's tab dragged along the strip takes the other pane with it.
        func stripKeepsSplitTogether() async {
            guard let brave = controller.chrome as? BraveChrome else { return }
            splits.endAll()
            let space = model.currentSpace
            let (p, q) = (model.newTab(url: url("/A"), select: false), model.newTab(url: url("/B"), select: false))
            let others = ["/C", "/D"].map { model.newTab(url: url($0), select: false) }
            let mine = [p, q] + others
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            space.tabs = mine + space.tabs.filter { tab in !mine.contains { $0 === tab } }
            model.structureDidChange()
            splits.makeSplit(p, q, focus: p)
            await sleep(0.1)
            var order = model.stripTabs.filter { $0 !== p }
            if let last = order.firstIndex(where: { $0 === others[1] }) { order.insert(p, at: last + 1) }
            brave.strip.commitDrop(of: p, order: order)
            brave.strip.layoutTabs(animated: false)
            check(todayOrder(mine).elementsEqual(others + [p, q], by: ===) && splits.group(for: p)?.tabs == [p, q],
                  "Horizontal: a split's tab dragged along the strip brings the other pane, still split")
            check(splits.group(for: p).flatMap { brave.strip.splitBandFrame($0.id) }.map { $0.width > 0 } == true,
                  "…and the two keep their shared band")
            await sleep(0.1)
            UndoCenter.shared.undo(in: model)
            await sleep(0.2)
            check(todayOrder(mine).elementsEqual(mine, by: ===) && splits.group(for: p)?.tabs == [p, q], "one undo step puts both back")
        }

        /// 11c. A pill dragged along the row reorders the panes in the page; pulled out of the row,
        /// its tab leaves the split.
        func dragsPillsAlongTheRow() async {
            guard let arc, let view = spaceView else { return }
            splits.endAll()
            check(ArcSplitRowView.dragKind(dx: 9, dy: 2, option: false, panes: 2) == .pill, "a sideways drag on a pill moves the pill")
            check(ArcSplitRowView.dragKind(dx: 2, dy: 9, option: false, panes: 2) == .split, "a drag up or down moves the whole split")
            check(ArcSplitRowView.dragKind(dx: 9, dy: 0, option: true, panes: 2) == .split, "…and so does any drag with ⌥")
            let space = model.currentSpace
            let (p, q, r, o) = (model.newTab(url: url("/A"), select: false), model.newTab(url: url("/B"), select: false),
                                model.newTab(url: url("/C"), select: false), model.newTab(url: url("/D"), select: false))
            let mine = [p, q, r, o]
            defer {
                splits.endAll()
                for tab in mine where model.contains(tab) { model.close(tab) }
            }
            space.tabs = mine + space.tabs.filter { tab in !mine.contains { $0 === tab } }
            model.structureDidChange()
            splits.makeSplit(p, q, focus: p)
            layout()
            await sleep(0.1)
            guard let row = view.splitRow(for: p) else { check(false, "the split's row"); return }
            row.testDragPill(0, to: row.bounds.maxX - 12)
            check(row.testDraggedSlot == 1, "the left pill dragged right takes the right slot")
            let shown = row.testDisplayedFrames
            check(shown.count == 2 && shown[0].minX > shown[1].minX && shown[1].minX < row.bounds.midX,
                  "…following the pointer while the other pill makes room")
            let before = splits.view.paneFramesByTab
            row.testDropPill()
            layout()
            check(splits.group(for: p)?.tabs == [q, p] && row.testPillTabs.elementsEqual([q, p], by: ===),
                  "let go: the panes trade places in the page and the row")
            if let fp = splits.view.pane(for: p)?.frame, let fq = splits.view.pane(for: q)?.frame {
                check(fq.maxX < fp.minX && before[ObjectIdentifier(p)].map { $0.minX < fq.minX + 1 } == true, "…the right page is on the left now")
            }
            if !Motion.reduceMotion {
                check(splits.view.pane(for: p)?.layer?.animation(forKey: "kite.rearrange") != nil, "…sliding there")
            }
            check(todayOrder(mine).prefix(2).elementsEqual([q, p], by: ===), "the tab list follows the panes")
            await sleep(0.1)
            check(UndoCenter.shared.undoTitle(in: model) == "Undo Arrange Split View", "one undo step")
            UndoCenter.shared.undo(in: model)
            await sleep(0.2)
            check(splits.group(for: p)?.tabs == [p, q], "undo swaps them back")

            // Three panes: the first pill to the middle.
            guard let group = splits.group(for: p), splits.add(r, to: group, beside: q, edge: .right) else { check(false, "a third pane"); return }
            layout()
            guard let row3 = view.splitRow(for: p) else { check(false, "the row of three"); return }
            let middle = row3.pillFrames[1].midX
            row3.testDragPill(0, to: middle)
            check(row3.testDraggedSlot == 1, "over the middle pill: the middle slot")
            row3.testDropPill()
            check(splits.group(for: p)?.tabs == [q, p, r], "the first pane moves to the middle")
            await sleep(0.1)

            // Pulled out of the row: a drag of that tab alone. Dropped in the list, it leaves the split.
            arc.paneDragBegan(r)
            layout()
            check(view.splitRow(for: p).map { !$0.isHidden && $0.testPillTabs.elementsEqual([q, p], by: ===) } == true,
                  "pulled out: the row keeps the other two panes")
            arc.sidebar.performDrop(tab: r, url: nil, at: point(in: view.row(for: o), 0.9))
            arc.dragEnded()
            layout()
            check(splits.group(for: r) == nil && splits.group(for: p)?.tabs == [q, p] && todayOrder(mine).last === r,
                  "dropped in the list: that tab left the split, the others stay split")
            oneRow("after a pill left")
            await sleep(0.1)
            check(UndoCenter.shared.undoTitle(in: model) == "Undo Remove from Split View", "one undo step")
            UndoCenter.shared.undo(in: model)
            await sleep(0.2)
            check(splits.group(for: r)?.count == 3, "undo puts it back into the split")
            // Two panes: the other one shows as a tab of its own while one is pulled out.
            splits.detach(r)
            model.select(p)   // the press on the pill
            arc.paneDragBegan(p)
            layout()
            check(view.row(for: q).map { !$0.isHidden } == true && view.splitRow(for: q).map(\.isHidden) ?? true,
                  "a pill of two pulled out: the other pane shows as a tab of its own")
            arc.sidebar.performDrop(tab: p, url: nil, at: point(in: view.row(for: o), 0.9))
            arc.dragEnded()
            layout()
            check(splits.group(for: q) == nil && splits.groups.allSatisfy { !$0.contains(p) }, "…and once dropped the split is over")
            check(model.selectedTab === p && controller.webContainer.pageView === p.webView, "the tab pulled out stays in front, on its own")
            oneRow("after the split ended")
        }

        /// 11d. The pointer resting on a sleeping split's pill (or a prediction of one of its panes)
        /// wakes every pane, so a click shows them all at once; not in Balanced.
        func hoverWakesEveryPane() async {
            splits.endAll()
            Predict.ignoresNetwork = true   // the feature stops on a metered network
            defer { Predict.ignoresNetwork = false }
            Preferences.shared.performanceMode = .performance
            guard Predict.allowed else { print("  note Predict not allowed here (low power, thermal or network): no hover wake"); return }
            let (s1, s2, other) = (model.newTab(url: url("/C"), select: false), model.newTab(url: url("/D"), select: false),
                                   model.newTab(url: url("/E"), select: false))
            defer {
                hover(nil)
                splits.endAll()
                for tab in [s1, s2, other] where model.contains(tab) { model.close(tab) }
                Preferences.shared.performanceMode = .performance
            }
            splits.makeSplit(s1, s2, focus: s1)
            model.select(other)
            _ = await until(5) { other.webView != nil && !other.isLoading }
            func sleepBoth() async {
                hover(nil)
                await sleep(0.1)
                for tab in [s1, s2] where tab.isLive { model.unload(tab) }
                _ = await until(2) { !s1.isLive && !s2.isLive }
            }
            /// The pointer on the right pill (Vertical) or tab (Horizontal); nil: off it.
            func hover(_ tab: Tab?) {
                if let row = spaceView?.splitRow(for: s1) {
                    row.testHover(tab.map { $0 === s1 ? 0 : 1 })
                    if tab == nil { Preconnect.hoverTab(nil, in: nil) }
                } else {
                    Preconnect.hoverTab(tab, in: model)
                }
            }
            await sleepBoth()
            check(!s1.isLive && !s2.isLive, "both panes asleep")
            hover(s2)
            check(await until(4) { s1.isLive && s2.isLive }, "the pointer resting on one pane of a sleeping split wakes both")
            check(Preloader.isWoken(s1) && Preloader.isWoken(s2), "…as tabs woken ahead of time")
            hover(nil)
            hover(s2)
            model.select(s2)
            await sleep(0.1)
            check(s1.isLive && s2.isLive && !Preloader.isWoken(s1) && !Preloader.isWoken(s2), "clicked: both panes are the user's, loaded")
            model.select(other)
            await sleepBoth()

            Preferences.shared.performanceMode = .balanced
            hover(s1)
            await sleep(0.5)
            check(!s1.isLive && !s2.isLive, "Balanced: resting on the split wakes neither pane")
            hover(nil)

            Preferences.shared.performanceMode = .performance
            Preloader.shared.preloadTabs([s1], in: model, wakeFirst: true)
            check(await until(4) { s1.isLive && s2.isLive }, "a pointer prediction of one pane wakes both")
            Preloader.shared.pointerPredictionChanged(in: model, keeping: s1)
            await sleep(Preloader.shared.timings.tabGrace + 0.3)
            check(s1.isLive && s2.isLive && Preloader.isWoken(s2), "…and while the prediction keeps one, the other stays awake")
        }

        func center(of tab: Tab) -> NSPoint {
            guard let frame = splits.view.pane(for: tab)?.frame else { return .zero }
            return NSPoint(x: frame.midX, y: frame.midY)
        }

        func optionClick() async {
            Preferences.shared.performanceMode = .performance
            Predict.ignoresNetwork = true   // the feature stops on a metered network
            defer { Predict.ignoresNetwork = false }
            UserDefaults.standard.removeObject(forKey: SplitManager.optionClickKey)
            let page = model.newTab(url: url("/links"))
            guard await until(5, { page.webView?.url?.path == "/links" && page.webView?.isLoading == false }),
                  let view = page.webView else { check(false, "links page"); return }
            await sleep(0.3)
            let link = url("/F")
            var preloaded: WKWebView?
            if Predict.allowed {
                page.hoveredLink = link
                page.preloadableLink = link
                // Plain http loads hidden only for a host in history, which typing looks up (real sites are https).
                Preloader.shared.preloadPages([url("/G")], in: model, load: [true])
                _ = await until(5) { Preloader.shared.page?.url == self.url("/G") }
                Preloader.shared.preloadPages([], in: model, load: [])
                Preloader.shared.hoverLink(link, in: view, of: page)
                if await until(5, { Preloader.shared.page?.url == link && Preloader.shared.page?.host.webView?.isLoading == false }) {
                    preloaded = Preloader.shared.page?.host.webView
                }
                if preloaded == nil { print("  note preload stats: \(Predict.stats.filter { $0.key.hasPrefix("skip") })") }
                check(preloaded != nil, "hovering the link loads its page hidden")
            } else {
                print("  note Predict not allowed here (low power, thermal or network): no hover preload")
            }
            let width = (try? await view.evaluateJavaScript("innerWidth")) as? Double ?? 0
            let point = CGPoint(x: 40, y: 20)
            await AgentInput.testLinkClick(view, css: point, viewportWidth: width, flags: .option)
            let opened = await until(5) { self.splits.group(for: page)?.count == 2 }
            let pane = splits.group(for: page)?.tabs.first { $0 !== page }
            check(opened && pane?.url?.path == "/F", "⌥-click opens the link in a pane beside the page")
            check(model.selectedTab === pane, "…and focuses it")
            if let preloaded { check(pane?.webView === preloaded, "…which takes over the page loaded for the hovered link") }
            check(page.webView?.url?.path == "/links", "the page itself stays")
            splits.endAll()
            // Off: ⌥-click downloads, as in Safari.
            model.select(page)
            SettingsStore.set(SplitManager.optionClickKey, false)
            check(!splits.openLink(link, from: page), "with the setting off, ⌥-click is not a split")
            if view.isChromium, AppPaths.isOverridden {
                await sleep(0.3)
                await AgentInput.testLinkClick(view, css: point, viewportWidth: width, flags: .option)
                check(await until(4) { DownloadManager.shared.items.contains { $0.sourceURL == link && $0.finished } }
                      && splits.group(for: page) == nil, "…Chromium downloads the link normally")
            }
            UserDefaults.standard.removeObject(forKey: SplitManager.optionClickKey)
            model.close(page)
        }

        // MARK: Shots

        func shots(_ a: Tab, _ b: Tab, _ d: Tab) async {
            splits.endAll()
            // Favicons like real sites' (data and loopback pages have none).
            let colors: [String: NSColor] = ["A": .systemOrange, "B": .systemBlue, "C": .systemGreen, "D": .systemPink, "E": .systemPurple]
            for tab in model.allTabs {
                let letter = String(tab.url?.path.dropFirst() ?? "")
                if let color = colors[letter] { tab.favicon = Self.icon(letter, color) }
            }
            splits.makeSplit(a, b, focus: a)
            await sleep(0.8)
            await shot("panes-2")
            if controller.chrome is BraveChrome { await stripShot("strip-2") }
            await sidebarShot("sidebar-2")
            if let arc = controller.chrome as? ArcChrome, let row = arc.sidebar.currentSpace?.splitRow(for: a) {
                row.testHover(1)
                await sidebarShot("sidebar-2-hover")
                row.testHover(nil)
                model.select(d)
                await sleep(0.3)
                await sidebarShot("sidebar-2-inactive")
                model.select(a)
                await sleep(0.3)
                // A pill dragged along the row, halfway to the other slot.
                arc.root.layoutSubtreeIfNeeded()
                if let row = arc.sidebar.currentSpace?.splitRow(for: a) {
                    row.testDragPill(0, to: row.pillFrames[0].midX + row.pillFrames[0].width * 0.7)
                    await sidebarShot("sidebar-2-pill-drag")
                    row.testCancelPill()
                }
                // The whole split picked up by its row: the slot it leaves stays open.
                if let group = splits.group(for: a) {
                    arc.splitDragBegan(group)
                    await sleep(0.3)
                    await sidebarShot("sidebar-2-row-drag")
                    arc.dragEnded()
                    await sleep(0.2)
                    // In a group, then pinned.
                    if let other = model.currentSpace.tabs.first(where: { splits.group(for: $0) == nil && $0 !== d }) {
                        let tabGroup = model.createGroup(with: [other], title: "Trip")
                        arc.moveSplit(group, to: .group(tabGroup.id, 1))
                        await sleep(0.4)
                        await sidebarShot("sidebar-2-in-group")
                        arc.moveSplit(group, to: .today(0))
                    }
                    arc.moveSplit(group, to: .pinned(0))
                    await sleep(0.4)
                    await sidebarShot("sidebar-2-pinned")
                    arc.moveSplit(group, to: .today(0))
                    await sleep(0.3)
                }
            }
            splits.add(d, to: splits.visible!, beside: b, edge: .right)
            await sleep(0.5)
            await sidebarShot("sidebar-3")
        }

        static func icon(_ letter: String, _ color: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                let text = NSAttributedString(string: letter, attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .bold),
                                                                            .foregroundColor: NSColor.white])
                let size = text.size()
                text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
                return true
            }
        }

        /// The window as rendered in process, the split panes' pages drawn from their snapshots.
        func render() async -> NSBitmapImageRep? {
            guard let window = controller.window, let view = window.contentView, let layer = view.layer else { return nil }
            layout()
            await sleep(0.35)
            let scale: CGFloat = 2
            let size = view.bounds.size
            guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.scaleBy(x: scale, y: scale)
            if view.isFlipped { context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1) }
            view.effectiveAppearance.performAsCurrentDrawingAppearance { layer.render(in: context) }
            guard let base = context.makeImage() else { return nil }
            let rep = NSBitmapImageRep(cgImage: base)
            rep.size = size
            var pages: [(NSRect, NSImage, CGFloat)] = []
            if let group = splits.visible, controller.webContainer.pageView === splits.view {
                for tab in group.tabs {
                    guard let pane = splits.view.pane(for: tab), let page = tab.webView else { continue }
                    let image: NSImage? = await withCheckedContinuation { done in page.takeSnapshot(with: nil) { image, _ in done.resume(returning: image) } }
                    if let image { pages.append((pane.convert(pane.bounds, to: nil), image, splits.view.style.paneRadius)) }
                }
            } else if let page = model.selectedTab?.webView, page.window != nil {
                let image: NSImage? = await withCheckedContinuation { done in page.takeSnapshot(with: nil) { image, _ in done.resume(returning: image) } }
                if let image { pages.append((page.convert(page.bounds, to: nil), image, 0)) }
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            for (frame, image, radius) in pages {
                let inset = frame.insetBy(dx: radius > 0 ? 1.5 : 0, dy: radius > 0 ? 1.5 : 0)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: inset, xRadius: max(0, radius - 1.5), yRadius: max(0, radius - 1.5)).addClip()
                image.draw(in: frame)
                NSGraphicsContext.restoreGraphicsState()
            }
            // What draws over the pages: the pane handle and a drop preview.
            if let cg = NSGraphicsContext.current?.cgContext ?? NSGraphicsContext(bitmapImageRep: rep)?.cgContext {
                for overlay in splits.view.overlayLayers where controller.webContainer.pageView === splits.view {
                    let frame = splits.view.convert(overlay.frame, to: nil)
                    cg.saveGState()
                    cg.translateBy(x: frame.minX, y: frame.maxY)
                    cg.scaleBy(x: 1, y: -1)
                    view.effectiveAppearance.performAsCurrentDrawingAppearance { overlay.render(in: cg) }
                    cg.restoreGState()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        func shot(_ name: String) async {
            guard let dir = LaunchArguments.string("KiteSplitShots"), let rep = await render(),
                  let data = rep.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: URL(fileURLWithPath: "\(dir)/split-\(name).png"))
            print("  shot \(dir)/split-\(name).png")
        }

        /// The tab strip (Horizontal).
        func stripShot(_ name: String) async {
            guard let dir = LaunchArguments.string("KiteSplitShots"), let rep = await render(), let cg = rep.cgImage,
                  let part = cg.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: 2 * BraveTabStrip.height)),
                  let data = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:]) else { return }
            try? data.write(to: URL(fileURLWithPath: "\(dir)/split-\(name).png"))
            print("  shot \(dir)/split-\(name).png")
        }

        /// The top of the sidebar, down past the split row.
        func sidebarShot(_ name: String) async {
            guard let dir = LaunchArguments.string("KiteSplitShots"), let arc = controller.chrome as? ArcChrome,
                  let rep = await render(), let cg = rep.cgImage, let view = controller.window?.contentView else { return }
            let sidebar = arc.sidebar.convert(arc.sidebar.bounds, to: nil)
            // The top of the sidebar: Pinned, the divider and the first Today rows.
            let bottom = max(0, sidebar.maxY - 440)
            let crop = NSRect(x: 0, y: bottom, width: sidebar.maxX + 8, height: view.bounds.height - bottom)
            let pixels = CGRect(x: crop.minX * 2, y: (view.bounds.height - crop.maxY) * 2, width: crop.width * 2, height: crop.height * 2)
            guard let part = cg.cropping(to: pixels),
                  let data = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:]) else { return }
            try? data.write(to: URL(fileURLWithPath: "\(dir)/split-\(name).png"))
            print("  shot \(dir)/split-\(name).png")
        }

        // MARK: Fixture

        nonisolated static func route(_ path: String) -> SelfTestHTTPServer.Response {
            var response = SelfTestHTTPServer.Response()
            let name = String(path.split(separator: "?").first ?? "")
            // `-KiteSplitDarkPages YES`: dark pages (the Vertical sidebar follows them).
            let dark = ProcessInfo.processInfo.arguments.contains("-KiteSplitDarkPages")
            // /K and /L: a dark blue page and a light pink one (whatever the flag), for the sidebar's colors.
            let tones = ["/K": ("#101a3d", "#dde6f0"), "/L": ("#f6c7d8", "#3a1f27")]
            let colors = tones.merging(dark ? ["/A": ("#1d1b18", "#e9e3da"), "/B": ("#161b22", "#dde6f0"), "/C": ("#17201a", "#dcebd8"),
                                 "/D": ("#221a1d", "#f0dde3"), "/E": ("#1c1a24", "#e2def0"), "/F": ("#201d12", "#efe7c9")]
                : ["/A": ("#f4efe6", "#3b3024"), "/B": ("#e7eef8", "#1f2b3a"), "/C": ("#eef6ec", "#21331d"),
                          "/D": ("#f7ecef", "#3a1f27"), "/E": ("#f0eef8", "#29243a"), "/F": ("#fff8e1", "#3a3217")]) { a, _ in a }
            func page(_ title: String, _ colors: (String, String), body: String = "") -> Data {
                Data(("<!doctype html><title>\(title)</title><body style='margin:0;background:\(colors.0);color:\(colors.1);"
                      + "font:15px -apple-system;height:2000px'><h1 style='margin:0;padding:28px 32px 8px;font-size:26px'>\(title)</h1>"
                      + "<p style='padding:0 32px;max-width:560px;line-height:1.6'>A page shown in a split pane. Panes keep "
                      + "their own history, scroll and focus.</p>\(body)</body>").utf8)
            }
            switch name {
            case "/links":
                response.body = page("Links", ("#ffffff", "#222"), body: "<a id='f' href='/F' style='position:absolute;left:0;top:0;"
                                     + "display:block;width:200px;height:40px;background:#cde'>F</a>")
            default:
                let title = ["/A": "Field notes", "/B": "Flight times", "/C": "Garden plan", "/D": "Reading list",
                             "/E": "Recipes", "/F": "Linked page", "/K": "Night train", "/L": "Peony farm"][name] ?? "Page"
                response.body = page(title, colors[name] ?? ("#fff", "#222"))
            }
            return response
        }
    }
}
#endif
