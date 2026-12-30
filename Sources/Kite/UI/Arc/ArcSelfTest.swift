#if DEBUG
import AppKit

/// Debug-only checks of the Arc sidebar's drag and drop, folders, split view,
/// Peek policy, MRU switching and the full-screen layout. They drive the same
/// functions the dragging delegates call (`ArcSidebarView.performDrop`,
/// `ArcBottomBar.performDrop`, `ArcSplitDropZone.side` + `dropOnContent`) on
/// the real window, then check the model.
///
/// Run invisibly (never writes the session file):
///   Kite -KiteBackground YES -restoreSession NO -interface arc -KiteArcSelfTest YES
/// Prints "ARC SELFTEST: n passed, m failed" and quits.
@MainActor
enum ArcSelfTest {
    private static var started = false

    static func runIfRequested(_ chrome: ArcChrome) {
        guard LaunchArguments.bool("KiteArcSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let runner = Runner(chrome)
            runner.run()
            runner.edgeFade()
            runner.groups { runner.vertical {
                print(runner.log.joined(separator: "\n"))
                print("ARC SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(runner.failed == 0 ? 0 : 1) }
            } }
        }
    }

    @MainActor private final class Runner {
        let chrome: ArcChrome
        var log: [String] = []
        var passed = 0
        var failed = 0
        var model: BrowserModel { chrome.model }
        var sidebar: ArcSidebarView { chrome.sidebar }

        init(_ chrome: ArcChrome) { self.chrome = chrome }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func layout() {
            chrome.root.needsLayout = true
            chrome.root.layoutSubtreeIfNeeded()
            sidebar.currentSpace?.layoutRows(animated: false)
        }

        var spaceView: ArcSpaceView { sidebar.currentSpace! }

        /// `view` is drawn behind each of `others` (same superview).
        func document(contains view: NSView, below others: [NSView]) -> Bool {
            guard let list = view.superview?.subviews, let index = list.firstIndex(of: view) else { return false }
            return others.allSatisfy { other in list.firstIndex(of: other).map { $0 > index } ?? false }
        }

        /// A point in sidebar coordinates at `fraction` of a row's height.
        func point(in view: NSView, _ fraction: CGFloat) -> NSPoint {
            let f = view.frame
            let p = NSPoint(x: f.midX, y: f.minY + f.height * fraction)
            return sidebar.convert(p, from: view.superview)
        }

        var names: [ObjectIdentifier: String] = [:]
        func name(_ tab: Tab) -> String { names[ObjectIdentifier(tab)] ?? "?" }
        func tabs(_ list: [Tab]) -> String { list.map(name).joined(separator: ",") }

        /// Simulates a sidebar drag: drag begins (row hidden), the pointer goes
        /// to `target()` (computed on the drag-time layout), drop, drag ends.
        @discardableResult
        func drag(_ tab: Tab, to target: () -> NSPoint) -> ArcDropTarget? {
            chrome.dragBegan(tab)
            layout()
            let point = target()
            let dropTarget = sidebar.dropTarget(at: point)
            sidebar.showGap(dropTarget)       // what draggingUpdated does
            layout()
            if case .group = dropTarget {
                check(sidebar.dropTarget(at: point) == dropTarget, "group target stays put after opening its gap")
            }
            sidebar.performDrop(tab: tab, url: nil, at: point)
            chrome.dragEnded()
            layout()
            return dropTarget
        }

        func makeTab(_ name: String) -> Tab {
            let tab = model.newTab(url: URL(string: "about:blank#\(name)"), select: false)
            names[ObjectIdentifier(tab)] = name
            return tab
        }

        func run() {
            log.append("Arc self-test")
            chrome.setSidebarHidden(false, animated: false)
            chrome.dismissCommandBar(restoreFocus: false)
            let space = model.currentSpace
            let names = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
            var t: [String: Tab] = [:]
            for name in names { t[name] = makeTab(name) }
            model.select(t["A"]!)
            layout()

            // 0. Auto-unload frees memory of idle background tabs without closing them,
            //    and never unloads at once tabs last viewed long ago (restored session or layout switch).
            let stale = makeTab("stale")
            _ = stale.makeWebView()
            stale.lastActive = Date().addingTimeInterval(-3 * 86400)
            let savedSince = Preferences.shared.interfaceSince
            chrome.controller.unloadIdleTabsIfNeeded(force: true)
            check(model.allTabs.contains { $0 === stale } && stale.isLive,
                  "a tab last viewed 3 days ago, opened in this run, isn't unloaded right away")
            let grouped = makeTab("grouped")
            _ = grouped.makeWebView()
            let keptGroup = model.createGroup(with: [grouped], title: "susu")
            grouped.lastActive = Date().addingTimeInterval(-3 * 86400)
            grouped.openedAt = Date().addingTimeInterval(-13 * 3600)
            stale.openedAt = Date().addingTimeInterval(-13 * 3600)
            Preferences.shared.interfaceSince = Date().addingTimeInterval(-13 * 3600)
            chrome.controller.unloadIdleTabsIfNeeded(force: true)
            check(model.allTabs.contains { $0 === stale } && !stale.isLive,
                  "after 12 h unused in this layout, it is unloaded from memory instead of closed")
            check(model.allTabs.contains { $0 === grouped } && grouped.groupID == keptGroup.id && !grouped.isLive,
                  "grouped tabs stay in their group and unload from memory instead of closing")
            // Manual Archive closes the tab into Recently Closed.
            model.archive(stale)
            check(!model.allTabs.contains { $0 === stale }, "manual Archive closes the tab")
            model.close(grouped)
            Preferences.shared.interfaceSince = savedSince

            // 1. Today → empty Pinned (drop above the divider).
            drag(t["A"]!) { self.pointAboveDivider() }
            check(t["A"]!.kind == .pinned && space.pinned == [t["A"]!], "drop on Pinned pins the tab")

            // 2. Folder: drop on its header files the tab.
            let folder = model.arcNewFolder(named: "Work")
            layout()
            let target2 = drag(t["B"]!) { self.point(in: self.spaceView.folderRow(for: folder)!, 0.55) }
            check(target2 == .folder(folder.id, 0), "folder header middle targets the folder (\(String(describing: target2)))")
            check(t["B"]!.folderID == folder.id && t["B"]!.kind == .pinned, "dropped tab is in the folder")

            // 3. Lower half of a child: after it, inside the folder.
            drag(t["C"]!) { self.point(in: self.spaceView.row(for: t["B"]!)!, 0.8) }
            check(space.children(of: folder) == [t["B"]!, t["C"]!], "drop below a child keeps it in the folder (\(tabs(space.children(of: folder))))")

            // 4. Upper half of the first child: before it.
            drag(t["D"]!) { self.point(in: self.spaceView.row(for: t["B"]!)!, 0.2) }
            check(space.children(of: folder) == [t["D"]!, t["B"]!, t["C"]!], "drop above a child inserts before it")

            // 5. Drag a child out above a top-level tab.
            drag(t["B"]!) { self.point(in: self.spaceView.row(for: t["A"]!)!, 0.2) }
            let items5 = space.pinnedItems()
            check(items5.count == 3 && items5[0].tab === t["B"]! && items5[1].tab === t["A"]! && items5[2].folder === folder,
                  "drag out of a folder to the top level")
            check(t["B"]!.folderID == nil && space.children(of: folder) == [t["D"]!, t["C"]!], "folder lost the tab")

            // 6. Bottom of the last child: leaves the folder (after it).
            let target6 = drag(t["E"]!) { self.point(in: self.spaceView.row(for: t["C"]!)!, 0.92) }
            check(target6 == .pinned(3), "bottom edge of the last child targets after the folder (\(String(describing: target6)))")
            check(space.pinnedItems().last?.tab === t["E"]!, "tab placed after the folder")

            // 7. Collapsed folder: dropping on it files the tab and keeps it closed.
            model.arcSetCollapsed(folder, true)
            layout()
            drag(t["E"]!) { self.point(in: self.spaceView.folderRow(for: folder)!, 0.5) }
            check(space.children(of: folder) == [t["D"]!, t["C"]!, t["E"]!] && folder.isCollapsed,
                  "drop on a collapsed folder appends to it")
            check(spaceView.row(for: t["E"]!)?.isHidden == true, "children of a collapsed folder are hidden")

            // 8. Session round trip keeps folders.
            if let data = try? PropertyListEncoder().encode(SessionRecord(windows: [model.record])),
               let decoded = try? PropertyListDecoder().decode(SessionRecord.self, from: data), let window = decoded.windows.first {
                let restored = BrowserModel(record: window)
                let rs = restored.currentSpace
                let rf = rs.folders.first
                check(rs.folders.count == 1 && rf?.name == "Work" && rf?.isCollapsed == true && rf?.position == folder.position,
                      "folders persist in the session")
                check(rf.map { rs.children(of: $0).map(\.id) } == space.children(of: folder).map(\.id), "folder children persist")
                for tab in restored.allTabs { tab.close() }
            } else {
                check(false, "session encodes")
            }
            // Old sessions (no folder fields) still decode.
            let legacy = TabRecord(id: UUID(), kind: .pinned, url: nil, homeURL: nil, title: "x", state: nil, lastActive: nil)
            check(legacy.folderID == nil, "TabRecord stays backward compatible")

            // 9. A top-level tab above a folder leaves: the folder keeps its place.
            check(folder.position == 2, "folder after two top-level tabs (\(folder.position))")
            drag(t["B"]!) { self.point(in: self.spaceView.row(for: t["F"]!)!, 0.2) }
            let bIndex = space.tabs.firstIndex(of: t["B"]!), fIndex = space.tabs.firstIndex(of: t["F"]!)
            check(t["B"]!.kind == .normal && bIndex != nil && bIndex! + 1 == fIndex,
                  "drag to Today above a row unpins and inserts before it")
            check(folder.position == 1 && space.pinnedItems()[1].folder === folder, "folder stays right after A")

            // 10. Favorites.
            drag(t["F"]!) { NSPoint(x: self.sidebar.pill.frame.midX, y: self.sidebar.pill.frame.maxY + 3) }
            check(t["F"]!.kind == .favorite && model.favorites.contains(t["F"]!), "drop above the space title makes a favorite")

            // 11. Ungroup keeps the tabs where the folder was.
            model.arcSetCollapsed(folder, false)
            model.arcUngroup(folder)
            check(space.folders.isEmpty && tabs(space.pinned) == "A,D,C,E", "ungroup (\(tabs(space.pinned)))")

            // 12. Drop on a space icon moves the tab there.
            model.addSpace(name: "Second", icon: "star.fill")
            model.selectSpace(at: 0)
            layout()
            let bar = sidebar.bottomBar
            let iconPoint = bar.testCenterOfSpace(1)
            check(bar.spaceIndex(at: iconPoint) == 1, "space icon hit test")
            check(bar.performDrop(tab: t["G"]!, at: iconPoint), "drop on a space icon accepted")
            check(model.spaces[1].tabs.first === t["G"]!, "tab moved to the other space")
            check(!bar.performDrop(tab: t["H"]!, at: bar.testCenterOfSpace(0)), "drop on the current space is refused")

            // 13. Drop on the page splits it with the current tab.
            model.select(t["A"]!)
            layout()
            chrome.dragBegan(t["H"]!)
            layout()
            if let zone = chrome.activeDropZone {
                let right = NSPoint(x: zone.bounds.maxX - 20, y: zone.bounds.midY)
                let target = zone.target(at: right, dragging: t["H"]!)
                check(target == .page(.right), "right edge previews the right pane")
                check(zone.target(at: NSPoint(x: zone.bounds.midX, y: zone.bounds.maxY - 10), dragging: t["H"]!) == .page(.bottom),
                      "bottom edge previews a pane below")
                if let target { chrome.dropOnContent(t["H"]!, target) }
            } else {
                check(false, "drop zone appears while dragging")
            }
            chrome.dragEnded()
            layout()
            let group = chrome.splitGroup(for: t["A"]!)
            check(group?.tabs == [t["A"]!, t["H"]!], "split group [current, dropped]")
            check(chrome.controller.webContainer.pageView === chrome.splitView, "split view is shown")
            check(chrome.card.isSplit, "card switches to split style")
            check(t["A"]!.keepAlive && t["H"]!.keepAlive, "split panes are kept loaded")
            check(chrome.splitView.pane(for: t["H"]!)?.isFocused == true, "dropped tab is focused")

            // 14. Two Today tabs split: one combined sidebar row.
            chrome.makeSplit(t["H"]!, t["I"]!)
            layout()
            check(chrome.splitGroup(for: t["A"]!) == nil, "re-splitting a tab ends its old split")
            check(spaceView.splitRow(for: t["H"]!) != nil && spaceView.row(for: t["I"]!)?.isHidden == true,
                  "Today split shows one combined row")
            let iIndex = space.tabs.firstIndex(of: t["I"]!), hIndex = space.tabs.firstIndex(of: t["H"]!)
            check(iIndex != nil && hIndex != nil && abs(iIndex! - hIndex!) == 1, "split tabs are adjacent")

            // 15. Closing one pane ends the split; the partner stays selected.
            model.select(t["I"]!)
            chrome.close(t["I"]!)
            layout()
            check(chrome.splitGroups.isEmpty, "closing a pane ends the split")
            check(model.selectedTab === t["H"]!, "partner keeps the focus")
            check(chrome.controller.webContainer.pageView === t["H"]!.webView, "single web view again")
            check(!t["H"]!.keepAlive, "keep-alive released")

            // 16. Peek policy.
            let favorite = Tab(url: URL(string: "https://mail.google.com/mail/u/0/"))
            model.insert(favorite, select: false)
            model.move(favorite, to: .favorites, index: .max)
            check(!chrome.shouldPeek(from: favorite, to: URL(string: "https://accounts.google.com/x")!), "same site stays")
            check(chrome.shouldPeek(from: favorite, to: URL(string: "https://github.com/x")!), "other site peeks")
            check(!chrome.shouldPeek(from: t["H"]!, to: URL(string: "https://github.com/x")!), "Today tabs never peek")
            check(ArcChrome.siteKey(URL(string: "https://news.bbc.co.uk/a")!) == "bbc.co.uk", "site key co.uk")

            // 17. MRU / previous tab.
            model.select(t["A"]!)
            model.select(t["D"]!)
            model.select(t["H"]!)
            check(tabs(chrome.recentTabs(limit: 3)) == "H,D,A", "recent tabs in MRU order")
            check(chrome.previousTabID == t["D"]!.id, "previous tab")
            layout()
            // Arc's "Recent Tab Indicator" is off by default: no extra highlight.
            check(spaceView.row(for: t["D"]!)?.rowState == .normal, "previous tab is not highlighted")
            chrome.handleSwitcherKey(backward: false)
            check(chrome.switcher?.highlightedTab === t["D"]!, "⌃Tab highlights the previous tab")
            chrome.handleSwitcherKey(backward: false)
            check(chrome.switcher?.highlightedTab === t["A"]!, "⌃Tab again goes further back")
            chrome.finishSwitcher(commit: true)
            check(model.selectedTab === t["A"]!, "releasing ⌃ switches")

            let compact = TabSwitcher(controller: chrome.controller, tabs: Array(model.stripTabs.prefix(5)), start: 0)
            compact.frame = NSRect(x: 0, y: 0, width: 340, height: 300)
            compact.layoutSubtreeIfNeeded()
            check(compact.tabCount == 5 && compact.subviews.first.map { compact.bounds.contains($0.frame) } == true,
                  "five recent tabs fit a narrow window")

            // 18. Multi-select ⌘-click → split.
            chrome.toggleMultiSelect(t["H"]!)
            check(chrome.multiSelectedTabs() == [t["A"]!, t["H"]!], "⌘-click selects current + clicked")
            chrome.addSplitRequested()
            check(chrome.splitGroup(for: t["A"]!)?.tabs == [t["A"]!, t["H"]!], "⌃⇧= splits the selection")
            chrome.closeSplitRequested()
            check(chrome.splitGroups.isEmpty, "⌃⇧− closes the split")

            // 19. The shared commands (every preset) answer Arc's menu items.
            let clear = NSMenuItem(title: "", action: #selector(BrowserWindowController.clearUnpinnedTabs(_:)), keyEquivalent: "")
            check(chrome.controller.responds(to: clear.action!), "Clear Unpinned reaches the window controller")
            check(chrome.controller.validateMenuItem(clear), "Clear Unpinned enabled with Today tabs")
            chrome.controller.clearUnpinnedTabs(nil)
            check(space.tabs.isEmpty && !space.pinned.isEmpty, "⌘⇧K clears Today, keeps Pinned")

            // 20. Full-screen layout (simulated: entering full screen for real would take over the display).
            chrome.fullScreenChanged(NSWindow.willEnterFullScreenNotification)
            layout()
            let bounds = chrome.root.bounds
            check(chrome.cardFrame.minX == chrome.sidebar.frame.maxX && chrome.cardFrame.maxX == bounds.maxX - ArcMetrics.cardInset,
                  "full screen: card beside the sidebar")
            chrome.setSidebarHidden(true, animated: false)
            layout()
            check(chrome.cardFrame == bounds, "full screen, sidebar hidden: card edge to edge")
            chrome.setSidebarHidden(false, animated: false)
            chrome.fullScreenChanged(NSWindow.willExitFullScreenNotification)
            layout()
            check(chrome.cardFrame.minY == ArcMetrics.cardInset, "windowed again")
            sidebarOnRight()

            splitEntryPoints()
            splitSurvivesSleep()
            removingEarlierSpace()
            folderPositions()
            designChecks()
        }

        // 20b. Settings ▸ Appearance ▸ Sidebar on the right: everything mirrors around it.
        func sidebarOnRight() {
            func side(_ right: Bool) {
                Preferences.shared.arcSidebarOnRight = right
                NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
                layout()
            }
            side(true)
            let b = chrome.root.bounds, bar = sidebar.frame, card = chrome.cardFrame, inset = ArcMetrics.cardInset
            check(bar.maxX == b.maxX && bar.minY == 0 && bar.height == b.height, "right: the sidebar runs down the right edge (\(bar))")
            check(card.minX == inset && card.maxX == bar.minX && card.minY == inset, "right: the card from the left margin to the sidebar (\(card))")
            check(chrome.inkEdge == .trailing && chrome.sheet.edge == .trailing && chrome.sheet.zone == bar.width,
                  "right: the colorful sidebar mirrors the page's right edge")
            let lights = chrome.controller.browserWindow.trafficLightsX?.first ?? -1
            check(lights > bar.minX && lights < bar.minX + 30, "right: the traffic lights sit at the sidebar's top left (\(lights))")
            // Dragging the edge: the pointer's distance from the right edge is the width.
            let width = bar.width
            chrome.resizeSidebar(to: b.maxX - 300)
            layout()
            check(sidebar.frame.width == 300 && sidebar.frame.maxX == b.maxX && chrome.cardFrame.maxX == sidebar.frame.minX,
                  "right: dragging the edge leftwards widens the sidebar")
            chrome.resizeSidebar(to: b.maxX - width)
            chrome.endResize()
            layout()
            // A tab dragged out of the sidebar: the split drop zone covers the card.
            if let other = model.currentSpace.tabs.first(where: { $0 !== model.selectedTab }) ?? model.favorites.first(where: { $0 !== model.selectedTab }),
               model.selectedTab != nil {
                chrome.dragBegan(other)
                check(chrome.activeDropZone?.frame == chrome.cardFrame, "right: the split drop zone covers the card")
                chrome.dragEnded()
            }
            // Hidden: off past the right edge; the card takes the whole window.
            chrome.setSidebarHidden(true, animated: false)
            layout()
            check(sidebar.frame.minX >= b.maxX && chrome.cardFrame.maxX == b.maxX - ArcMetrics.hiddenCardInset,
                  "right, hidden: the sidebar waits past the right edge")
            chrome.showOverlay()
            check(sidebar.superview !== chrome.root && chrome.isSidebarOnScreen, "right, hidden: the edge reveals the sidebar")
            chrome.setSidebarHidden(false, animated: false)
            layout()
            check(sidebar.superview === chrome.root && sidebar.frame.maxX == b.maxX, "right: docked again from the overlay")
            side(false)
            check(sidebar.frame.minX == 0 && chrome.cardFrame.minX == sidebar.frame.maxX && chrome.inkEdge == .leading
                  && chrome.sheet.edge == .leading, "back on the left")
        }

        // 25. Arc's measured look (docs/arc-ui-spec.md, "Measured on a live Arc").
        func designChecks() {
            let space = model.currentSpace
            chrome.dismissCommandBar(restoreFocus: false)
            for tab in space.tabs { model.close(tab) }
            layout()
            if let window = chrome.controller.window, let close = window.standardWindowButton(.closeButton),
               let parent = close.superview, let dots = sidebar.subviews.compactMap({ $0 as? ArcWindowControls }).first {
                let event = NSEvent.plainClick(in: window)
                dots.mouseExited(with: event)
                let point = parent.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), from: close)
                let target = parent.hitTest(parent.convert(point, to: parent.superview))
                check(close.layer?.opacity == 0 && (target === close || target?.isDescendant(of: close) == true),
                      "idle dots leave mouse hits on the native window control")
                dots.mouseEntered(with: event)
                check(close.layer?.opacity == 1 && close.isEnabled, "hover reveals the native window controls")
                dots.mouseExited(with: event)
                dots.detach()
                check(close.layer?.opacity == 1 && dots.superview == nil, "leaving Arc restores system drawing")
                dots.attach(to: window, in: sidebar)
                if let zoom = window.standardWindowButton(.zoomButton) {
                    let closeBefore = close.convert(close.bounds, to: nil)
                    let zoomBefore = zoom.convert(zoom.bounds, to: nil)
                    window.title = "Titlebar Relayout Regression Check"
                    window.contentView?.superview?.needsLayout = true
                    window.contentView?.superview?.layoutSubtreeIfNeeded()
                    let closeAfter = close.convert(close.bounds, to: nil)
                    let zoomAfter = zoom.convert(zoom.bounds, to: nil)
                    check(abs(closeBefore.midX - closeAfter.midX) < 0.5 && abs(closeBefore.midY - closeAfter.midY) < 0.5
                          && abs(zoomBefore.midX - zoomAfter.midX) < 0.5 && abs(zoomBefore.midY - zoomAfter.midY) < 0.5
                          && abs(closeAfter.midX - ArcMetrics.trafficLightX) < 1.5,
                          "green zoom button and traffic lights stay put across titlebar relayout (zoom \(zoomBefore.origin) -> \(zoomAfter.origin))")
                }
            } else { check(false, "window controls installed in the native titlebar") }
            check(chrome.card.cornerRadius == 6 && ArcMetrics.itemRadius == 12, "card r6, items r12")
            check(!spaceView.testDividerShown, "no divider without Today tabs")
            let newTabY = spaceView.testNewTabFrame.minY
            check(newTabY > 0 && newTabY.truncatingRemainder(dividingBy: ArcMetrics.rowPitch) == 0,
                  "without Today tabs New Tab stays on the row pitch (\(newTabY))")
            let a = makeTab("design-a"), b = makeTab("design-b")
            model.select(a)
            layout()
            check(spaceView.testDividerShown, "divider with Today tabs")
            if let ra = spaceView.row(for: a), let rb = spaceView.row(for: b) {
                check(ra.frame.height == 36 && abs(rb.frame.minY - ra.frame.minY) == 41, "rows 36 pt on a 41 pt pitch")
                check(ra.frame.minX == 8 && ra.frame.width == sidebar.bounds.width - 16, "rows span 8 … width − 8")
            } else { check(false, "design rows exist") }
            // Pill: host only; buttons only while hovered; placeholder with no page.
            check(!sidebar.pill.testButtonsVisible, "pill buttons hidden until hover")
            sidebar.pill.setHovered(true)
            let selectedHasURL = model.selectedTab?.url != nil
            check(sidebar.pill.testButtonsVisible == selectedHasURL, "pill buttons on hover")
            sidebar.pill.setHovered(false)
            check(sidebar.pill.frame.height == 36 && sidebar.pill.frame.minY == 46, "pill 36 pt at y 46")
            // New Tab lights up while the bar is open for a new tab.
            chrome.showCommandBar(.newTab)
            check(spaceView.isNewTabActive, "New Tab row active with the new-tab command bar")
            chrome.dismissCommandBar(restoreFocus: false)
            check(!spaceView.isNewTabActive, "New Tab row back to normal")
            check(chrome.sharedStyle.commandBarLook?.width == 766, "Arc command bar look")
            // Titles without the site name.
            check(Tab.arcTrimSiteName("Kite - Wikipedia", host: "en.wikipedia.org") == "Kite", "title trims ' - Wikipedia'")
            check(Tab.arcTrimSiteName("OS - macOS 27 - Apple", host: "www.apple.com") == "OS - macOS 27", "title trims ' - Apple'")
            check(Tab.arcTrimSiteName("A - B", host: "example.com") == "A - B", "title keeps unrelated dashes")
            check(Tab.arcTrimSiteName("Wikipedia", host: "wikipedia.org") == "Wikipedia", "title alone stays")
            // Closing animates the list (the row leaves the model's rows at once).
            model.close(b)
            check(spaceView.row(for: b) == nil, "closed tab's row is gone")
            model.close(a)
            layout()
            privateWindow()
        }

        // 26. Private windows: Arc's incognito look, the command bar instead of a blank tab.
        func privateWindow() {
            guard let app = NSApp.delegate as? AppDelegate else { check(false, "app delegate"); return }
            app.newPrivateWindow(nil)
            guard let controller = app.windows.last, controller.model.isPrivate, let arc = controller.chrome as? ArcChrome else {
                check(false, "private window opens with the Arc chrome"); return
            }
            check(controller.model.allTabs.isEmpty, "private window has no blank tab")
            check(arc.isCommandBarOpen, "private window opens the command bar")
            check(arc.palette == .incognito, "private window uses the incognito palette")
            check(arc.sidebar.currentSpace?.testHeaderTitle == "Private Tabs", "private header reads Private Tabs")
            arc.dismissCommandBar(restoreFocus: false)
            controller.window?.close()
        }

        /// Both panes of the visible split show their own web view.
        func checkPanes(_ label: String) {
            layout()
            guard let group = chrome.visibleSplit else { check(false, "\(label): split is visible"); return }
            let shown = group.tabs.allSatisfy { tab in
                guard let pane = chrome.splitView.pane(for: tab), let webView = tab.webView else { return false }
                return webView.superview === pane
            }
            check(shown && chrome.controller.webContainer.pageView === chrome.splitView, "\(label): both panes show their page")
        }

        func endSplits() {
            for group in chrome.splitGroups { chrome.endSplit(group) }
            layout()
        }

        // 21. Every way into a split leaves no pane blank (the web view shown alone
        //     before is moved into its pane, not dropped by the page area).
        func splitEntryPoints() {
            let p = makeTab("P"), q = makeTab("Q"), r = makeTab("R"), s = makeTab("S")
            model.select(p)
            layout()
            chrome.makeSplit(p, q, focus: q)                       // context menu
            checkPanes("Open in Split View")
            endSplits()
            model.select(p)
            layout()
            check(chrome.dropOnContent(r, .page(.left)), "drop on the page accepted")   // drag to the page
            checkPanes("drop on the page")
            endSplits()
            model.select(q)
            layout()
            chrome.toggleMultiSelect(s)                            // ⌘-click + ⌃⇧=
            chrome.addSplitRequested()
            checkPanes("⌃⇧= with two selected tabs")
            endSplits()
            model.select(p)
            layout()
            chrome.openInSplit(URL(string: "about:blank#split")!)  // command bar, split mode
            checkPanes("command bar split")
            endSplits()
            let pinned = tabNamed("A")
            model.select(pinned)
            layout()
            let peekTab = Tab(url: URL(string: "about:blank#peek"))
            peekTab.owner = model
            chrome.showPeek(peekTab, opener: pinned)
            check(chrome.controller.targetTab === peekTab, "page commands target the Peek")
            chrome.openPeekAsTab(split: true)                      // Peek ▸ Open in Split View
            checkPanes("Peek split")
            check(chrome.controller.targetTab === model.selectedTab, "page commands target the selected tab again")
            endSplits()
        }

        func tabNamed(_ name: String) -> Tab { model.allTabs.first { self.name($0) == name }! }

        // 22. A pane that sleeps keeps its split and comes back when the split is
        //     shown; the visible split's panes survive the live-tab cap.
        func splitSurvivesSleep() {
            let p = tabNamed("P"), q = tabNamed("Q"), r = tabNamed("R")
            chrome.makeSplit(p, q, focus: p)
            model.select(r)
            layout()
            check(!p.keepAlive && !q.keepAlive, "hidden split is not kept alive")
            q.discard()
            check(chrome.splitGroup(for: q)?.tabs == [p, q], "a sleeping pane stays in its split")
            model.select(p)
            checkPanes("slept pane after reselecting")
            check(p.keepAlive && q.keepAlive, "visible split kept alive")
            model.select(r)          // split hidden: its panes may sleep after the user's setting
            q.lastActive = .distantPast
            p.lastActive = .distantPast
            model.select(p)          // shown again: both panes live
            TabLifecycle.shared.sweep(olderThan: nil)
            check(p.isLive && q.isLive, "tab sleep spares the visible split")
            check(chrome.splitGroup(for: q) != nil, "split survives tab sleep")
            checkPanes("after tab sleep")
            endSplits()
        }

        // 23. Deleting a space left of the current one keeps the current space.
        func removingEarlierSpace() {
            model.addSpace(name: "Third", icon: "star.fill")
            let third = model.currentSpace
            guard let second = model.spaces.firstIndex(where: { $0.name == "Second" }), model.currentSpaceIndex > second else {
                check(false, "space setup"); return
            }
            model.removeSpace(at: second)
            check(model.currentSpace === third, "removing an earlier space keeps the current one")
            model.selectSpace(at: 0)
            layout()
        }

        // 24. Folder positions follow every pinned-list edit.
        func folderPositions() {
            let space = model.currentSpace
            let tops = space.pinned.filter { space.isTopLevel($0) }
            guard tops.count >= 3 else { check(false, "folder setup (\(tops.count) pinned)"); return }
            let folder = model.arcNewFolder(named: "Mid")
            folder.position = 2
            let x = makeTab("X")
            func order() -> String {
                space.pinnedItems().map { $0.folder != nil ? "[F]" : name($0.tab!) }.joined(separator: ",")
            }
            let before = order()
            model.move(x, to: .pinned, index: 0)
            check(folder.position == 3 && space.pinnedItems()[3].folder === folder,
                  "pinning above a folder moves it down (\(order()))")
            model.move(x, to: .tabs, index: 0)
            check(folder.position == 2 && order() == before, "unpinning above a folder moves it back (\(order()))")
            model.move(x, to: .pinned, index: .max)
            check(folder.position == 2 && space.pinnedItems().last?.tab === x, "pinning at the end leaves the folder (\(order()))")
            model.move(x, to: .tabs, index: 0)
            model.arcUngroup(folder)
            check(space.folders.isEmpty, "folder removed")
        }

        // MARK: 27. Tab groups (shared with the Brave layout, shown among Today tabs)

        func menuItem(_ menu: NSMenu, _ title: String) -> NSMenuItem? {
            for item in menu.items {
                if item.title == title { return item }
                if let sub = item.submenu, let found = menuItem(sub, title) { return found }
            }
            return nil
        }

        func invoke(_ menu: NSMenu, _ title: String) {
            guard let item = menuItem(menu, title), let owner = item.menu, let index = owner.items.firstIndex(of: item) else {
                check(false, "menu has \"\(title)\"")
                return
            }
            owner.performActionForItem(at: index)
        }

        func groupMenu(for tab: Tab) -> NSMenu {
            let menu = NSMenu()
            for item in chrome.groupMenuItems(for: tab) { menu.addItem(item) }
            return menu
        }

        /// Runs `steps` one after another, each `delay` seconds after the previous one
        /// (collapse animations need real time), then `done`.
        func sequence(_ steps: [(TimeInterval, () -> Void)], done: @escaping () -> Void) {
            guard let (delay, step) = steps.first else { done(); return }
            step()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.sequence(Array(steps.dropFirst()), done: done) }
        }

        var g: [String: Tab] = [:]
        var work: TabGroup!
        var other: TabGroup!
        let wait = Motion.scaled(ArcGroupMetrics.collapseDuration) + 0.25

        func groups(_ done: @escaping () -> Void) {
            sequence([
                (0.05, groupCreate),
                (0.05, groupEditor),
                (0.05, groupLayout),
                // Each delay runs after its step: the collapse and expand animations finish first.
                (wait, groupCollapse),
                (wait, groupCollapseEnd),
                (0.02, groupExpandEnd),
                (wait, groupReduceMotion),
                (0.02, groupReduceMotionEnd),
                (wait, groupSelection),
                (wait, groupCollapsedActive),
                (wait, groupFlyoutHover),
                (0.02, groupFlyoutLeave),
                (0.02, groupFlyout),
                (0.05, groupClose),
                (0.05, groupDrags),
                (0.05, groupReorder),
                (0.05, groupPersistence),
                (0.05, groupSpaces),
                (0.05, groupActions),
                (0.3, groupInterfaceSwitch),
                (0.3, groupInterfaceSwitchBack),
            ], done: done)
        }

        func header(_ group: TabGroup) -> ArcGroupHeaderView? { sidebar.currentSpace?.groupHeader(for: group) }
        func row(_ name: String) -> ArcTabRowView? { spaceView.row(for: g[name]!) }

        func groupCreate() {
            log.append("Tab groups")
            chrome.dismissCommandBar(restoreFocus: false)
            if model.currentSpaceIndex != 0 { model.selectSpace(at: 0) }
            let space = model.currentSpace
            for tab in space.tabs { model.close(tab) }
            for name in ["u2", "g3", "g2", "g1", "u1"] { g[name] = makeTab(name) }   // Today lists newest first
            model.select(g["u1"]!)
            layout()
            check(tabs(space.tabs) == "u1,g1,g2,g3,u2", "group setup (\(tabs(space.tabs)))")
            // Context menu: the first group, then "Add Tab to Group ▸ <group>".
            invoke(groupMenu(for: g["g1"]!), "Add Tab to New Group")
            work = model.group(for: g["g1"]!)
            check(work != nil && model.liveGroups.count == 1, "Add Tab to New Group makes a group")
            guard let work else { return }
            let menu = groupMenu(for: g["g2"]!)
            check(menuItem(menu, "Add Tab to Group")?.submenu?.items.contains { $0.title == TabGroupActions.displayName(work, in: model) } == true,
                  "Add Tab to Group lists the group")
            invoke(menu, TabGroupActions.displayName(work, in: model))
            model.add(g["g3"]!, to: work)
            check(model.tabs(in: work) == [g["g1"]!, g["g2"]!, g["g3"]!] && tabs(space.tabs) == "u1,g1,g2,g3,u2",
                  "tabs join the group in place (\(tabs(space.tabs)))")
            check(menuItem(groupMenu(for: g["g2"]!), "Remove from Group") != nil, "grouped tab offers Remove from Group")
            check(chrome.groupMenuItems(for: space.pinned.first!).isEmpty, "pinned tabs keep folders, not groups")
            layout()
        }

        func groupEditor() {
            // The context menu starts naming the new group in its own header (async).
            check(header(work)?.nameField != nil, "a new group's name can be typed in its header")
            header(work)?.nameField?.stringValue = "Nope"
            header(work)?.nameField?.end(commit: false)
            check(work.title.isEmpty && header(work)?.nameField == nil, "Escape keeps the old name")
            invoke(chrome.groupMenu(for: work), "Rename…")
            header(work)?.nameField?.stringValue = " Work "
            header(work)?.nameField?.end(commit: true)
            layout()
            check(work.title == "Work" && header(work)?.chip.displayedName == "Work", "Rename… names the group in place")
            pickColor(.red, for: work)
            check(work.color == .red, "the menu's color row recolors the group")
            pickColor(.blue, for: work)
            check(work.color == .blue, "…again")
            layout()
        }

        /// Presses a color in the group menu's row.
        func pickColor(_ color: TabGroupColor, for group: TabGroup) {
            let row = chrome.groupMenu(for: group).items.compactMap { $0.view as? TabGroupColorRow }.first
            check(row?.swatches.count == 9, "the group menu has the nine colors")
            _ = row?.swatches.first { $0.color == color }?.accessibilityPerformPress()
        }

        func groupLayout() {
            guard let h = header(work), let r1 = row("g1"), let r2 = row("g2"), let r3 = row("g3"), let u1 = row("u1"), let u2 = row("u2"),
                  let box = spaceView.container(for: work) else { check(false, "group rows exist"); return }
            let inset = ArcGroupMetrics.inset, indent = ArcGroupMetrics.indent
            check(h.frame.height == ArcGroupMetrics.headerHeight && h.frame.height == u1.frame.height
                  && abs(h.frame.minY - u1.frame.maxY - 5) < 0.5,
                  "header: a tab row's height, under the tab above it (\(h.frame))")
            check(h.frame.minX == u1.frame.minX && h.frame.maxX == u1.frame.maxX, "header spans the card")
            check(r1.frame.minX == u1.frame.minX + indent && r1.frame.maxX == u1.frame.maxX - inset,
                  "group tabs indented \(indent) pt, \(inset) pt from the card's right edge")
            check(r1.frame.minY == h.frame.maxY + ArcGroupMetrics.headerGap && abs(r2.frame.minY - r1.frame.maxY - 5) < 0.5,
                  "first tab right under the header, the rest on the list pitch")
            check(!box.isHidden && box.frame.minX == u1.frame.minX && box.frame.maxX == u1.frame.maxX
                  && box.frame.minY == h.frame.minY && box.frame.maxY == r3.frame.maxY + ArcGroupMetrics.bottomPadding,
                  "one container from the header to just under the last tab (\(box.frame))")
            check(abs(u2.frame.minY - box.frame.maxY - 5) < 0.5, "the next row keeps the list gap below the container")
            check(document(contains: box, below: [h, r1, r2, r3]), "the container lies behind the header and the tabs")
            let icon = h.convert(NSPoint(x: ArcGroupChipView.iconCenterX, y: 0), from: h.chip).x + h.frame.minX
            check(abs(icon - (u1.frame.minX + 18)) < 0.5, "the group icon sits in an ungrouped tab's favicon slot")
            check(h.chip.chevronOpen, "open: the chevron points down")
            check(h.chip.accessibilityLabel() == "Work, 3 tabs, expanded" && h.chip.accessibilityRole() == .button,
                  "chip is a button: \(h.chip.accessibilityLabel() ?? "")")
            check(h.closeButton.accessibilityLabel() == "Close Group" && !h.showsClose, "✕ is labeled and hidden without the pointer")
            check(h.chip.frame.width < h.frame.width / 2, "the name area hugs its name")
            // The card (Ardia): a 0.5 pt hairline of the tint at 30 %, the tint at 16 % inside, 12 pt corners.
            box.layer?.displayIfNeeded()
            box.updateLayer()
            let fillAlpha = box.layer?.backgroundColor?.alpha ?? 1
            let surface = ArcGroupMetrics.surface(work)
            check(box.layer?.borderWidth == ArcGroupMetrics.outlineWidth && box.layer?.borderColor == surface.stroke
                  && box.layer?.cornerRadius == 12,
                  "the card is outlined by a hairline of the group tint")
            check(h.chip.folderOpenness == 1 && !h.chip.showsSymbol, "an open group shows Ardia's open folder")
            check(abs(fillAlpha - ArcGroupMetrics.washOpacity) < 0.01, "the card's wash is the tint at 16 % (\(fillAlpha))")
        }

        var expandedU2: NSRect = .zero
        var headerFrame: NSRect = .zero

        func groupCollapse() {
            expandedU2 = row("u2")?.frame ?? .zero
            headerFrame = header(work)?.frame ?? .zero
            Motion.reduceMotionOverride = false
            _ = header(work)?.chip.accessibilityPerformPress()   // a click on the chip
            check(work.isCollapsed, "chip press collapses")
            // Animating: the tabs slide under the chip (not hidden yet), the rows below rise at once (model frames).
            let r2 = row("g2")
            check(r2?.isHidden == false && r2?.frame.minY == headerFrame.minY && r2?.alphaValue == 0,
                  "collapse: tabs slide under the chip and fade")
            check(row("u2")?.frame.minY == headerFrame.maxY + 5, "collapse: the rows below move up")
            let holdsSelected = model.selectedTab?.groupID == work.id
            check(header(work)?.chip.folderOpenness == (holdsSelected ? ArcFolderIconLayer.ajar : 0),
                  "collapsed: the folder closes (ajar while it shows the selected tab)")
        }

        func groupCollapseEnd() {
            let members = ["g1", "g2", "g3"].compactMap(row)
            check(members.count == 3 && members.allSatisfy { $0.isHidden && $0.alphaValue == 1 }, "collapse ends with the tabs hidden")
            let u2 = row("u2")
            let settled = u2?.layer?.animationKeys()?.isEmpty ?? true
            check(u2?.frame.minY == headerFrame.maxY + 5 && settled && header(work)?.frame == headerFrame,
                  "collapse ends at the right height (\(u2?.frame.minY ?? 0) = \(headerFrame.maxY + 5))")
            check(spaceView.container(for: work)?.frame == header(work)?.frame, "collapsed: the container holds the header alone")
            check(header(work)?.isAlone == true && header(work)?.chip.chevronOpen == false, "collapsed: the header is the card, chevron ›")
            check(header(work)?.chip.accessibilityLabel() == "Work, 3 tabs, collapsed", "label says collapsed")
            _ = header(work)?.chip.accessibilityPerformPress()
            check(!work.isCollapsed, "chip press expands")
            check(row("g1")?.isHidden == false, "expand: the tabs come back")
        }

        func groupExpandEnd() {
            let members = ["g1", "g2", "g3"].compactMap(row)
            check(members.count == 3 && members.allSatisfy { !$0.isHidden && $0.alphaValue == 1 }, "expand ends with the tabs shown")
            check(row("u2")?.frame == expandedU2 && (row("g3")?.layer?.animationKeys()?.isEmpty ?? true),
                  "expand ends at the right height (\(row("u2")?.frame ?? .zero) = \(expandedU2), \(row("g3")?.layer?.animationKeys() ?? []))")
            check((spaceView.container(for: work)?.frame.maxY ?? 0) == (row("g3")?.frame.maxY ?? -1) + ArcGroupMetrics.bottomPadding,
                  "expanded: the container reaches the last tab again")
        }

        func groupReduceMotion() {
            Motion.reduceMotionOverride = true
            let before = row("g2")?.frame
            model.setCollapsed(work, true)
            check(row("g2")?.frame == before && row("g2")?.alphaValue == 0, "Reduce Motion: tabs fade in place")
            check(row("u2")?.layer?.animationKeys()?.isEmpty ?? true, "Reduce Motion: rows below don't slide")
        }

        func groupReduceMotionEnd() {
            check(row("g2")?.isHidden == true, "Reduce Motion: collapsed (hidden \(row("g2")?.isHidden ?? false), alpha \(row("g2")?.alphaValue ?? -1))")
            Motion.reduceMotionOverride = nil
            model.setCollapsed(work, false)
            layout()
        }

        func groupSelection() {
            // Dia: collapsing the selected tab's group keeps it selected (the card shows it).
            model.select(g["g2"]!)
            model.setCollapsed(work, true)
            check(work.isCollapsed && model.selectedTab === g["g2"]!, "collapsing the selected tab's group keeps it selected")
            // Selecting a tab inside a collapsed group keeps it collapsed and shows that tab instead.
            model.select(g["g3"]!)
            check(work.isCollapsed && model.selectedTab === g["g3"]!, "selecting a hidden tab keeps its group collapsed")
            check(row("g3")?.isHidden == false && row("g2")?.isHidden == true, "the newly selected tab takes the card's slot")
            model.setCollapsed(work, false)
            layout()
            // Closing the selected tab skips tabs hidden in a collapsed group, even the most recent one.
            let extra = makeTab("extra")
            model.select(g["u2"]!)
            model.select(g["g1"]!)
            model.select(extra)
            model.setCollapsed(work, true)
            model.close(extra)
            check(model.selectedTab === g["u2"]! && work.isCollapsed, "closing skips a collapsed group's tabs")
            model.setCollapsed(work, false)
            model.select(g["u1"]!)
            layout()
            // A chip is only rebuilt when something it shows changed.
            let fourth = makeTab("fourth")
            model.add(fourth, to: work)
            layout()
            if let box = spaceView.container(for: work), let added = spaceView.row(for: fourth) {
                check(document(contains: box, below: [added]), "a tab that joins later is drawn over the container")
            }
            check(header(work)?.tabCount == 4 && header(work)?.chip.accessibilityLabel() == "Work, 4 tabs, expanded",
                  "chip counts a tab that joined")
            model.close(fourth)
            check(header(work)?.tabCount == 3 && header(work)?.chip.accessibilityLabel() == "Work, 3 tabs, expanded",
                  "chip counts a tab that closed")
            // Highlights of all rows come from one lookup per pass.
            chrome.toggleMultiSelect(g["g1"]!)
            check(row("u1")?.rowState == .multiSelected && row("g1")?.rowState == .multiSelected && row("g2")?.rowState == .normal,
                  "⌘-click highlights the current and the clicked tab only")
            chrome.clearMultiSelection()
            check(["u1", "g1", "g2", "g3", "u2"].allSatisfy { row($0)?.rowState == .normal }, "clearing it clears every row")
            layout()
        }

        /// A collapsed group that holds the selected tab: the card shows the header and that tab.
        func groupCollapsedActive() {
            model.select(g["g2"]!)
            model.setCollapsed(work, true)
            layout()
            guard let h = header(work), let r2 = row("g2"), let u1 = row("u1"), let u2 = row("u2"),
                  let box = spaceView.container(for: work) else { check(false, "collapsed card rows exist"); return }
            check(!r2.isHidden && r2.alphaValue == 1 && r2.isCurrent, "collapsed: the selected tab shows in the card")
            check(row("g1")?.isHidden == true && row("g3")?.isHidden == true, "collapsed: the other tabs hide")
            check(r2.frame.minX == u1.frame.minX + ArcGroupMetrics.indent && r2.frame.maxX == u1.frame.maxX - ArcGroupMetrics.inset
                  && r2.frame.minY == h.frame.maxY + ArcGroupMetrics.headerGap,
                  "collapsed: the selected tab sits indented under the header (\(r2.frame))")
            check(box.frame.minY == h.frame.minY && box.frame.maxY == r2.frame.maxY + ArcGroupMetrics.bottomPadding
                  && box.frame.minX == u1.frame.minX && box.frame.maxX == u1.frame.maxX,
                  "collapsed: one card around the header and the selected tab (\(box.frame))")
            check(abs(u2.frame.minY - box.frame.maxY - 5) < 0.5, "collapsed: the next row keeps the list gap")
            check(!h.isAlone && h.chip.chevronOpen == false, "collapsed with its tab: header inside the card, chevron ›")
            // Drops: on the shown tab it stays in the group, under the card it leaves.
            let onRow = sidebar.dropTarget(at: point(in: r2, 0.3))
            check(onRow == .group(work.id, 1), "a drop on the shown tab goes into the group (\(String(describing: onRow)))")
            let onHeader = sidebar.dropTarget(at: point(in: h, 0.9))
            check(onHeader == .group(work.id, 3), "the header's bottom still drops into the group (\(String(describing: onHeader)))")
            // Selecting outside: the card shrinks back to the header.
            model.select(g["u1"]!)
            layout()
            check(header(work)?.isAlone == true && spaceView.container(for: work)?.frame == header(work)?.frame
                  && row("g2")?.isHidden == true, "selecting outside: the card is the header again")
            check(row("u2")?.frame.minY == (header(work)?.frame.maxY ?? 0) + 5, "the rows below move up")
            // Hover: the header lights and shows ✕; the flyout opens after a short rest.
            Motion.reduceMotionOverride = true
            header(work)?.setHovered(true)
            check(header(work)?.showsClose == true, "hover shows ✕")
            check(!chrome.groupFlyout.isShown, "the flyout waits for the pointer to rest")
        }

        func groupFlyoutHover() {
            let flyout = chrome.groupFlyout
            check(flyout.isShown && flyout.group === work, "resting on a collapsed header opens the flyout")
            header(work)?.setHovered(false)
            check(header(work)?.showsClose == false, "✕ hides with the pointer")
        }

        func groupFlyoutLeave() {
            Motion.reduceMotionOverride = nil
            check(!chrome.groupFlyout.isShown, "leaving the header closes the flyout")
        }

        /// The flyout beside a collapsed group: "New" and the group's tabs, toward the page.
        func groupFlyout() {
            let flyout = chrome.groupFlyout
            guard let h = header(work) else { check(false, "header"); return }
            flyout.show(for: h)
            check(flyout.isShown && flyout.superview === chrome.root, "flyout shows in the window")
            let titles = flyout.rows.map(\.displayedTitle)
            let want = ["New"] + model.tabs(in: work).map(\.arcSidebarTitle)
            check(titles == want && flyout.rows.first?.tab == nil, "flyout lists New and the group's tabs (\(titles))")
            let anchor = h.convert(h.bounds, to: chrome.root)
            check(flyout.frame.minX >= anchor.maxX && flyout.frame.minX <= sidebar.frame.maxX + ArcGroupFlyout.gap
                  && abs(flyout.frame.minY - anchor.minY) < 0.5,
                  "left sidebar: the flyout opens right of the header, top-aligned (\(flyout.frame) vs \(anchor))")
            check(flyout.rows.allSatisfy { $0.accessibilityRole() == .button && !($0.accessibilityLabel() ?? "").isEmpty },
                  "flyout rows are labeled buttons")
            // Sidebar on the right: it opens toward the page, on the left.
            Preferences.shared.arcSidebarOnRight = true
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            layout()
            if let h = header(work) {
                flyout.show(for: h)
                let anchor = h.convert(h.bounds, to: chrome.root)
                check(flyout.frame.maxX <= anchor.minX && flyout.frame.maxX >= sidebar.frame.minX - ArcGroupFlyout.gap,
                      "right sidebar: the flyout opens left of the header (\(flyout.frame) vs \(anchor))")
            }
            Preferences.shared.arcSidebarOnRight = false
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            layout()
            // A tab in the flyout: selected, the flyout closes, the group stays collapsed and shows it.
            if let h = header(work) { flyout.show(for: h) }
            let pick = flyout.rows.first { $0.tab === g["g3"]! }
            _ = pick?.accessibilityPerformPress()
            layout()
            check(model.selectedTab === g["g3"]! && work.isCollapsed && !flyout.isShown, "a flyout tab opens and the flyout closes")
            check(row("g3")?.isHidden == false && row("g3")?.frame.minY == (header(work)?.frame.maxY ?? 0) + ArcGroupMetrics.headerGap,
                  "the picked tab shows in the collapsed card")
            // "New": a new tab at the end of the group, selected, the command bar open, still collapsed.
            if let h = header(work) { flyout.show(for: h) }
            _ = flyout.rows.first?.accessibilityPerformPress()
            let fresh = model.selectedTab
            check(fresh.map { model.tabs(in: work).last === $0 } == true && chrome.isCommandBarOpen && work.isCollapsed,
                  "flyout New opens a new tab in the group (last \(model.tabs(in: work).last === fresh), bar \(chrome.isCommandBarOpen), collapsed \(work.isCollapsed))")
            chrome.dismissCommandBar(restoreFocus: false)
            if let fresh { model.close(fresh) }
            // Expanding closes it; it never opens over an open group.
            if let h = header(work) { flyout.show(for: h) }
            model.setCollapsed(work, false)
            check(!flyout.isShown, "expanding closes the flyout")
            if let h = header(work) { flyout.show(for: h) }
            check(!flyout.isShown, "an open group has no flyout")
            model.select(g["u1"]!)
            layout()
        }

        /// ✕ on the header closes the group and its tabs (undoable).
        func groupClose() {
            let a = makeTab("t1"), b = makeTab("t2")
            let temp = model.createGroup(with: [a, b], title: "Temp", color: .purple)
            layout()
            guard let h = header(temp) else { check(false, "temp header"); return }
            check(h.closeButton.accessibilityRole() == .button, "✕ is a button")
            _ = h.closeButton.accessibilityPerformPress()
            layout()
            check(model.group(id: temp.id) == nil && !model.contains(a) && !model.contains(b) && header(temp) == nil,
                  "✕ closes the group and its tabs")
            check(model.liveGroups.contains { $0 === work }, "other groups stay")
        }

        func groupDrags() {
            let space = model.currentSpace
            let initial = header(work)?.frame
            chrome.dragBegan(g["u1"]!)
            layout()
            check(header(work)?.frame == initial, "lifting a tab keeps neighboring rows in place")
            let end = point(in: row("g3")!, 0.96)
            let append = ArcDropTarget.group(work.id, 3)
            check(sidebar.dropTarget(at: end) == append, "bottom edge appends to the group")
            sidebar.showGap(append)
            layout()
            check(sidebar.dropTarget(at: end) == append, "bottom target holds when the source slot closes above it")
            let last = point(in: row("g3")!, 1)
            check(sidebar.dropTarget(at: NSPoint(x: last.x, y: last.y + 22)) == append && spaceView.targetGroup == work.id,
                  "append slot stays active below the last tab")
            check(sidebar.dropTarget(at: NSPoint(x: last.x, y: last.y + 51)) == .today(3),
                  "dragging past the slot leaves the group")
            chrome.dragEnded()
            layout()
            drag(g["u1"]!) { self.point(in: self.row("g3")!, 0.97) }
            check(tabs(model.tabs(in: work)) == "g1,g2,g3,u1", "release on the bottom edge appends")
            drag(g["u1"]!) { self.point(in: self.row("g1")!, 0.22) }
            check(tabs(model.tabs(in: work)) == "u1,g1,g2,g3", "drag from last to first within a group")
            // Reorder down between two members.
            let t1 = drag(g["u1"]!) { self.point(in: self.row("g3")!, 0.2) }
            check(t1 == .group(work.id, 2) && model.tabs(in: work).map(name) == ["g1", "g2", "u1", "g3"],
                  "drag into a group between its tabs (\(String(describing: t1)), \(tabs(model.tabs(in: work))))")
            // Moving into the gutter at the last tab leaves the group.
            let t2 = drag(g["g3"]!) {
                let edge = self.point(in: self.row("u1")!, 0.92)
                return NSPoint(x: ArcMetrics.padding, y: edge.y)
            }
            check(g["g3"]!.groupID == nil && tabs(space.tabs) == "g1,g2,u1,g3,u2",
                  "drag out past the last tab leaves the group (\(String(describing: t2)), \(tabs(space.tabs)))")
            // Above the chip: before the group, ungrouped.
            drag(g["u1"]!) { self.point(in: self.header(work)!, 0.1) }
            check(g["u1"]!.groupID == nil && tabs(space.tabs) == "u1,g1,g2,g3,u2" && model.tabs(in: work).count == 2,
                  "drag above the chip: before the group (\(tabs(space.tabs)))")
            // On a collapsed chip: appended, stays collapsed.
            model.setCollapsed(work, true)
            layout()
            let t4 = drag(g["g3"]!) { self.point(in: self.header(work)!, 0.55) }
            check(t4 == .group(work.id, 2) && model.tabs(in: work).last === g["g3"]! && work.isCollapsed,
                  "drop on a collapsed chip appends (\(String(describing: t4)))")
            check(header(work)?.isDropTarget == false, "drop highlight cleared")
            model.setCollapsed(work, false)
            layout()
            // A pinned tab dropped in a group becomes a grouped Today tab; dragging it to Pinned ungroups it.
            let pinned = space.pinned.last!
            names[ObjectIdentifier(pinned)] = names[ObjectIdentifier(pinned)] ?? "pin"
            drag(pinned) { self.point(in: self.row("g2")!, 0.8) }
            check(pinned.kind == .normal && model.group(for: pinned) === work && model.tabs(in: work)[2] === pinned,
                  "pinned tab dropped into a group joins it")
            drag(pinned) { self.pointAboveDivider() }
            check(pinned.kind == .pinned && pinned.groupID == nil && model.tabs(in: work).count == 3, "back to Pinned leaves the group")
            check(tabs(space.tabs) == "u1,g1,g2,g3,u2", "list back in order (\(tabs(space.tabs)))")
        }

        func groupReorder() {
            let space = model.currentSpace
            g["o2"] = makeTab("o2")
            g["o1"] = makeTab("o1")
            other = model.createGroup(with: [g["o1"]!, g["o2"]!], title: "Other", color: .green)
            layout()
            check(tabs(space.tabs) == "o1,o2,u1,g1,g2,g3,u2", "second group at the top (\(tabs(space.tabs)))")
            // Drag the Work chip above Other's chip.
            chrome.groupDragBegan(work)
            layout()
            check(row("g1")?.isHidden == true && header(work)?.isHidden == true, "dragged group hides")
            let point = self.point(in: header(other)!, 0.2)
            let target = sidebar.groupDropTarget(at: point)
            sidebar.showGap(target)
            layout()
            check(target == .today(0) && (header(other)?.frame.minY ?? 0) >= ArcGroupMetrics.headerAdvance,
                  "group drop slot opens before Other (\(String(describing: target)))")
            sidebar.showGap(nil)
            check(sidebar.performGroupDrop(work, at: point), "group drop accepted")
            chrome.groupDragEnded()
            layout()
            check(tabs(space.tabs) == "g1,g2,g3,o1,o2,u1,u2", "drag the chip moves the whole group (\(tabs(space.tabs)))")
            // Over another group's tabs a group lands before or after it, never inside.
            chrome.groupDragBegan(work)
            layout()
            let inside = sidebar.groupDropTarget(at: self.point(in: row("o2")!, 0.5))
            check(inside == .today(2), "never inside another group (\(String(describing: inside)))")
            if let pinnedRow = space.pinned.first.flatMap({ spaceView.row(for: $0) }) {
                check(sidebar.groupDropTarget(at: self.point(in: pinnedRow, 0.5)) == nil, "groups stay out of Pinned")
            }
            sidebar.performGroupDrop(work, at: self.point(in: row("u2")!, 0.8))
            chrome.groupDragEnded()
            layout()
            check(tabs(space.tabs) == "o1,o2,u1,u2,g1,g2,g3" && model.tabs(in: work).count == 3, "group dropped at the end (\(tabs(space.tabs)))")
            model.moveGroup(work, toIndex: 2)
            layout()
            check(tabs(space.tabs) == "o1,o2,g1,g2,g3,u1,u2", "moveGroup")
        }

        func groupPersistence() {
            model.setCollapsed(other, true)
            guard let data = try? PropertyListEncoder().encode(SessionRecord(windows: [model.record])),
                  let window = try? PropertyListDecoder().decode(SessionRecord.self, from: data).windows.first else {
                check(false, "session encodes groups"); return
            }
            let restored = BrowserModel(record: window)
            let rw = restored.group(id: work.id), ro = restored.group(id: other.id)
            check(rw?.title == "Work" && rw?.color == .blue && rw?.isCollapsed == false && ro?.title == "Other" && ro?.isCollapsed == true,
                  "groups survive a session round trip")
            check(rw.map { restored.tabs(in: $0).map(\.id) } == model.tabs(in: work).map(\.id)
                  && ro.map { restored.tabs(in: $0).map(\.id) } == model.tabs(in: other).map(\.id), "group tabs survive")
            for tab in restored.allTabs { tab.close() }
            model.setCollapsed(other, false)
        }

        func groupSpaces() {
            model.addSpace(name: "Groups 2", icon: "star.fill")
            layout()
            let second = model.currentSpace
            check(model.liveGroups.isEmpty && spaceView.space === second, "a new space has no groups")
            let x = makeTab("x")
            check(menuItem(groupMenu(for: x), "Add Tab to New Group") != nil && menuItem(groupMenu(for: x), "Add Tab to Group") == nil,
                  "groups of other spaces aren't offered")
            model.selectSpace(at: 0)
            layout()
            // A tab moved to another space leaves its group.
            let index = model.spaces.firstIndex { $0 === second }!
            model.move(g["g3"]!, toSpaceAt: index)
            check(g["g3"]!.groupID == nil && model.tabs(in: work).count == 2, "moving a tab to another space ungroups it")
            check(sidebar.spaceView(for: second).groupHeader(for: work) == nil && header(work) != nil, "spaces don't mix groups")
            model.selectSpace(at: index)
            layout()
            check(model.liveGroups.isEmpty && !second.tabs.contains { $0.groupID != nil }, "the other space shows no group")
            model.selectSpace(at: 0)
            layout()
            check(model.liveGroups.map(\.id) == [other.id, work.id], "back: both groups")
        }

        func groupActions() {
            // New Tab in Group (group menu): a new tab at the end of the group, selected, command bar open.
            invoke(chrome.groupMenu(for: work), "New Tab in Group")
            let fresh = model.selectedTab
            check(fresh.map { model.tabs(in: work).last === $0 } == true && chrome.isCommandBarOpen, "New Tab in Group opens a new tab in the group")
            chrome.dismissCommandBar(restoreFocus: false)
            if let fresh { model.close(fresh) }
            // Ungroup keeps the tabs where they were; Close Group closes them.
            let otherTabs = model.tabs(in: other)
            invoke(chrome.groupMenu(for: other), "Ungroup")
            check(model.group(id: other.id) == nil && otherTabs.allSatisfy { $0.groupID == nil && model.contains($0) }, "Ungroup")
            let workTabs = model.tabs(in: work)
            let closeTitle = chrome.groupMenu(for: work).items.first { $0.title.hasPrefix("Close Group") }?.title ?? "Close Group"
            check(closeTitle == "Close Group", "Ardia's Close Group (\(closeTitle))")
            invoke(chrome.groupMenu(for: work), closeTitle)
            check(model.group(id: work.id) == nil && workTabs.allSatisfy { !model.contains($0) }, "Close Group closes its tabs")
            layout()
            check(header(work) == nil, "chip gone with its group")
            // Multi-select → new group.
            let a = g["u1"]!, b = g["u2"]!
            model.select(a)
            chrome.toggleMultiSelect(b)
            let menu = chrome.contextMenu(for: b)
            invoke(menu, "New Group with 2 Tabs")
            check(model.group(for: a) != nil && model.group(for: a) === model.group(for: b), "multi-select makes a group")
            // Ardia's group menu, in its order, and its actions.
            guard let made = model.group(for: a) else { return }
            let titles = chrome.groupMenu(for: made).items.map { $0.isSeparatorItem ? "-" : $0.title }
            check(titles == ["New Tab in Group", "Rename…", "Copy All Links", "Copy All Links as Markdown", "Duplicate Group", "-", "Color", "-",
                             "Pin Group", "Move to", "Customize", "Sort Tabs", "-", "Sleep Tabs", "Ungroup", "Close Group"],
                  "group menu in Ardia's order (\(titles))")
            let before = model.liveGroups.count
            invoke(chrome.groupMenu(for: made), "Duplicate Group")
            let twins = model.liveGroups.filter { $0 !== made && $0.title == made.title }
            check(model.liveGroups.count == before + 1 && twins.count == 1 && model.tabs(in: twins[0]).count == 2,
                  "Duplicate Group copies the group and its tabs")
            if let twin = twins.first { TabGroupActions.closeGroup(twin, in: chrome.controller) }
            invoke(chrome.groupMenu(for: made), "No Color")
            check(made.surface == .none && ArcGroupMetrics.surface(made).stroke == nil, "Customize ▸ No Color drops the card")
            pickColor(.purple, for: made)
            check(made.surface == .color && made.color == .purple, "a color brings it back")
            invoke(chrome.groupMenu(for: made), "Briefcase")
            check(made.icon == "briefcase.fill", "Customize ▸ icon")
            invoke(chrome.groupMenu(for: made), "Folder")
            check(made.icon == nil, "back to the folder icon")
            let tabTitles = chrome.contextMenu(for: g["u3"] ?? a).items.map { $0.isSeparatorItem ? "-" : $0.title }
            check(tabTitles.starts(with: ["Copy Link", "Copy Link as Markdown", "Duplicate"]) && tabTitles.contains("Move to")
                  && tabTitles.contains("Customize") && tabTitles.contains("Sleep Other Tabs") && tabTitles.last == "Close Tabs",
                  "tab menu in Ardia's order (\(tabTitles))")
            model.rename(a, to: "Renamed")
            check(a.displayTitle == "Renamed" && a.record.customTitle == "Renamed", "Rename… names the tab (saved)")
            model.rename(a, to: nil)
            check(a.customTitle == nil, "Reset Name")
        }

        var savedInterface: Any?
        var snapshot: [UUID: [UUID]] = [:]

        func groupSnapshot(_ m: BrowserModel) -> [UUID: [UUID]] {
            var groups: [UUID: [UUID]] = [:]
            for group in m.liveGroups { groups[group.id] = m.tabs(in: group).map(\.id) }
            return groups
        }

        func groupInterfaceSwitch() {
            if let group = model.liveGroups.first { model.updateGroup(group, title: "Keep", color: .orange) }
            snapshot = groupSnapshot(model)
            let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
            savedInterface = domain?["interface"]
            let controller = chrome.controller
            Preferences.shared.interface = .brave
            check(controller.chrome is BraveChrome && groupSnapshot(controller.model) == snapshot && !snapshot.isEmpty,
                  "Vertical → Horizontal keeps groups")
            controllerRef = controller
        }

        var controllerRef: BrowserWindowController?

        func groupInterfaceSwitchBack() {
            guard let controller = controllerRef else { return }
            Preferences.shared.interface = .arc
            guard let arc = controller.chrome as? ArcChrome else { check(false, "back to Vertical"); return }
            arc.root.layoutSubtreeIfNeeded()
            let shown = controller.model.liveGroups.allSatisfy { arc.sidebar.currentSpace?.groupHeader(for: $0)?.chip.displayedName == $0.title }
            check(groupSnapshot(controller.model) == snapshot && shown, "Horizontal → Vertical keeps groups and shows their chips")
            if let saved = savedInterface { UserDefaults.standard.set(saved, forKey: "interface") }
            else { UserDefaults.standard.removeObject(forKey: "interface") }
        }

        // MARK: ☰ menu, agents' groups, neutral chrome, page tone

        /// The window's Arc chrome now (the interface switch above installed a new one).
        var arc: ArcChrome { (chrome.controller.chrome as? ArcChrome) ?? chrome }

        func vertical(_ done: @escaping () -> Void) {
            menuButtonChecks()
            agentGroupChecks()
            neutralChrome()
            oldSession()
            pageTone { self.brightCenter(done) }   // the colorful sidebar: ArcGlassSelfTest
        }

        /// A dark page with something bright in the middle: the strip next to the sidebar
        /// decides, so the chrome stays black.
        func brightCenter(_ done: @escaping () -> Void) {
            log.append("Bright center, dark sides")
            let c = arc, m = c.model
            let html = "<title>Bright center</title><style>html,body{margin:0;height:100%;background:#000}div{position:fixed;left:18%;right:18%;top:0;bottom:0;background:#fff}</style><div></div>"
            let url = URL(string: "data:text/html;charset=utf-8," + (html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))!
            let tab = m.newTab(url: url, select: true)
            waitFor({ !tab.isLoading && c.pageTone.isDark != nil }) { ok in
                self.check(ok && c.pageTone.isDark == true && c.palette == .dark,
                           "a bright picture in the middle of a dark page: black chrome (the side next to the sidebar decides)")
                if m.contains(tab) { m.close(tab) }
                done()
            }
        }

        func menuButtonChecks() {
            log.append("☰ menu")
            let c = arc
            c.dismissCommandBar(restoreFocus: false)
            c.setSidebarHidden(false, animated: false)
            c.root.layoutSubtreeIfNeeded()
            let bar = c.sidebar!, menu = bar.menuButton, toggle = bar.toggleButton
            check(bar.searchTabs.accessibilityPerformPress() && TabSearchPanel.shared.isShown, "vertical search opens the tab picker")
            TabSearchPanel.shared.testDismiss()
            check(menu.superview === bar && !menu.isHidden && !toggle.isHidden,
                  "☰ shows next to the sidebar toggle at \(Int(bar.bounds.width)) pt")
            check(menu.frame.size == toggle.frame.size && menu.frame.midY == toggle.frame.midY && menu.frame.minX >= toggle.frame.maxX,
                  "same size and row as the toggle, right of it")
            check(menu.accessibilityLabel() == "Menu" && menu.accessibilityRole() == .menuButton, "accessibility: “Menu”, a menu button")
            check(menu.hoverColor == toggle.hoverColor && menu.pressedColor == toggle.pressedColor && menu.tintColor == toggle.tintColor,
                  "hover, press and ink like the neighbouring buttons")
            let titles = menu.menuBuilder?()?.items.map(\.title) ?? []
            let brave = AppMenu.build(controller: c.controller).items.map(\.title)
            check(!titles.isEmpty && titles == brave, "opens the Horizontal layout's app menu (\(titles.count) items)")
            check(["New tab", "Passwords", "History", "Bookmarks and lists", "Downloads", "AI agents", "Print…", "More tools", "Help", "Settings"]
                    .allSatisfy(titles.contains), "…with its items (History, Bookmarks, AI agents, Settings…)")
            let historyMenu = menu.menuBuilder?()?.items.first { $0.title == "History" }?.submenu
            if let historyMenu { historyMenu.delegate?.menuNeedsUpdate?(historyMenu) }   // a LazyMenu fills itself on open
            let history = historyMenu?.items.map(\.title) ?? []
            check(history.contains { $0.localizedCaseInsensitiveContains("restore") }, "History ▸ has Restore last session")
            // Narrow sidebars keep search and navigation clear of the traffic lights.
            let saved = bar.frame
            for width in [160, 178, 179, 200, 212, 213, 228, 246, 247, 300, 400] as [CGFloat] {
                bar.setFrameSize(NSSize(width: width, height: saved.height))
                bar.needsLayout = true
                bar.layoutSubtreeIfNeeded()
                let shown = [bar.toggleButton, bar.menuButton, bar.videoDownload, bar.searchTabs, bar.backButton, bar.forwardButton, bar.reloadButton].filter { !$0.isHidden }
                var overlap = false
                for (i, a) in shown.enumerated() { for b in shown[(i + 1)...] where a.frame.intersects(b.frame) { overlap = true } }
                let lightsClear = shown.allSatisfy { $0.frame.minX >= 70 }
                let fits = shown.allSatisfy { $0.frame.maxX <= width - 4 }
                check(!overlap && lightsClear && fits && !bar.backButton.isHidden && !bar.forwardButton.isHidden
                      && !bar.searchTabs.isHidden && bar.searchTabs.frame.maxX <= bar.backButton.frame.minX
                      && bar.reloadButton.frame.midX == bar.forwardButton.frame.midX
                      && bar.pill.frame.maxX < bar.reloadButton.frame.minX,
                      "\(Int(width)) pt: no overlap; ☰ \(menu.isHidden ? "hidden" : "shown"), toggle \(toggle.isHidden ? "hidden" : "shown"), reload \(bar.reloadButton.isHidden ? "hidden" : "shown")")
            }
            bar.frame = saved
            bar.needsLayout = true
            c.root.needsLayout = true
            c.root.layoutSubtreeIfNeeded()
        }

        func agentGroupChecks() {
            log.append("Agents' tabs (Vertical)")
            let c = arc, m = c.model
            if m.currentSpaceIndex != 0 { m.selectSpace(at: 0) }
            let mine = m.newTab(url: URL(string: "about:blank#mine"), select: true)
            let tab = Tab(url: URL(string: "about:blank#agent"))
            m.insertAgentTab(tab, client: "Test Agent")
            c.root.layoutSubtreeIfNeeded()
            c.sidebar.currentSpace?.layoutRows(animated: false)
            let group = m.groups.first { $0.agentClient == "Test Agent" }
            check(group?.title == "Test Agent" && m.currentSpace.tabs.contains(tab) && tab.kind == .normal && tab.folderID == nil
                  && !m.currentSpace.folders.contains { $0.agentClient != nil },
                  "an agent's tab goes into a tab group named after the agent, in Today (no folder)")
            check(m.selectedTab === mine && m.isAgentTab(tab), "…never selected")
            check(m.currentSpace.tabs.last === tab, "…below the user's Today tabs")
            check(group.flatMap { c.sidebar.currentSpace?.groupHeader(for: $0) }?.chip.displayedName == "Test Agent",
                  "the sidebar shows the agent's group chip")
            let other = m.newTab(url: URL(string: "about:blank#later"), select: true)
            check(m.currentSpace.tabs.last === tab && m.group(for: other) == nil, "the user's next new tab stays out of the agent's group")
            m.close(tab)
            check(!m.groups.contains { $0.agentClient != nil }, "the agent's group goes with its last tab")
            m.close(other)
            m.close(mine)
        }

        /// `color` for the light or dark appearance, in sRGB, composited over `base` (opaque).
        func flatten(_ color: NSColor, over base: NSColor = .white, dark: Bool) -> NSColor {
            var top = color, bottom = base
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                top = color.usingColorSpace(.sRGB) ?? color
                bottom = base.usingColorSpace(.sRGB) ?? base
            }
            let t = top.alphaComponent
            return NSColor(srgbRed: bottom.redComponent + (top.redComponent - bottom.redComponent) * t,
                           green: bottom.greenComponent + (top.greenComponent - bottom.greenComponent) * t,
                           blue: bottom.blueComponent + (top.blueComponent - bottom.blueComponent) * t, alpha: 1)
        }

        /// WCAG contrast of `ink` on `background` (both resolved for `dark`).
        func contrast(_ ink: NSColor, on background: NSColor, dark: Bool) -> CGFloat {
            let bg = flatten(background, dark: dark), fg = flatten(ink, over: bg, dark: dark)
            func luminance(_ c: NSColor) -> CGFloat {
                func l(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
                return 0.2126 * l(c.redComponent) + 0.7152 * l(c.greenComponent) + 0.0722 * l(c.blueComponent)
            }
            let (x, y) = (luminance(fg), luminance(bg))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }

        /// Perceived lightness of a layer's fill (0 black … 1 white).
        func lightness(_ color: CGColor?) -> CGFloat {
            guard let color, let c = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return -1 }
            return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
        }

        /// The ⌘T bar and the expanded address (⌘L / pill click) match the chrome: white or graphite.
        func barLooks(_ c: ArcChrome, dark: Bool, _ label: String) {
            for barMode in [CommandBarMode.newTab, .currentTab] {
                c.showCommandBar(barMode)
                let view = c.controller.commandBarView
                let panel = view?.subviews.first { $0 is FloatingPanel }
                if barMode == .newTab, let view, let panel {
                    let original = view.frame.size, total = view.suggestions.count
                    view.setFrameSize(NSSize(width: 500, height: 360))
                    view.layoutSubtreeIfNeeded()
                    check(view.bounds.contains(panel.frame), "command bar fits the smallest window")
                    view.setFrameSize(original)
                    view.layoutSubtreeIfNeeded()
                    check(view.suggestions.count == total, "growing the window restores available suggestions")
                }
                panel?.layoutSubtreeIfNeeded()
                panel?.displayIfNeeded()
                let l = lightness(panel?.layer?.backgroundColor)
                check((dark ? l < 0.15 : l > 0.97) && panel?.effectiveAppearance.arcIsDark == dark
                      && (barMode == .newTab || view?.anchorRect != nil),
                      "\(label): \(barMode == .newTab ? "⌘T bar" : "expanded address") is \(dark ? "graphite" : "white") (\(String(format: "%.3f", l)))")
                c.controller.dismissCommandBar(restoreFocus: false, animated: false)
            }
        }

        /// The Vertical layout's chrome is one neutral surface: white or black, never a
        /// space's colors; with no page to go by it follows the color mode.
        func neutralChrome() {
            log.append("Neutral chrome")
            let c = arc, m = c.model
            guard let window = c.controller.window else { check(false, "window"); return }
            c.dismissCommandBar(restoreFocus: false)
            let page = m.newTab(url: URL(string: "about:blank#neutral"), select: true)
            m.addSpace(name: "Colored", icon: "star.fill")
            let colored = m.currentSpace
            colored.theme = SpaceTheme(primary: "#C9868A", secondary: "#3A3F4B")   // an old build's theme
            m.updateSpace(colored)
            let savedAppearance = window.appearance
            for dark in [false, true] {
                let mode = dark ? "dark" : "light"
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                c.root.layoutSubtreeIfNeeded()
                let p = c.palette
                check(p == (dark ? ArcPalette.dark : ArcPalette.light) && p.titleInk == nil,
                      "\(mode): the chrome takes the neutral \(mode) palette in a space with an old colored theme")
                let fill = lightness(c.root.layer?.backgroundColor)
                check(dark ? fill < 0.06 : fill > 0.95, "\(mode): window background \(dark ? "black" : "white") (\(String(format: "%.3f", fill)))")
                check(c.sidebar.effectiveAppearance.arcIsDark == dark, "\(mode): sidebar ink follows the mode")
                let title = contrast(ArcColor.titleSelected, on: p.background, dark: dark)
                let icon = contrast(ArcColor.navIcon, on: p.background, dark: dark)
                let style = c.sharedStyle
                let bar = contrast(style.textPrimary, on: style.panelBackground, dark: dark)
                let look = style.commandBarLook
                let row = flatten(look?.selectionFill ?? .clear, over: flatten(style.panelBackground, dark: dark), dark: dark)
                let selected = contrast(look?.selectionText ?? .white, on: row, dark: dark)
                check(title >= 7 && icon >= 3 && bar >= 7 && selected >= 3,
                      "\(mode): readable (titles \(String(format: "%.1f", title)):1, icons \(String(format: "%.1f", icon)):1, ⌘T text \(String(format: "%.1f", bar)):1, selected row \(String(format: "%.1f", selected)):1)")
                barLooks(c, dark: dark, mode)
            }
            window.appearance = savedAppearance
            c.applyAppearanceMode()
            if let index = m.spaces.firstIndex(where: { $0 === colored }) { m.removeSpace(at: index) }
            if m.contains(page) { m.close(page) }
        }

        /// A Session.plist an older build wrote (space themes with gradients, intensity,
        /// grain, translucency) still loads: spaces, tabs and the stored theme intact.
        func oldSession() {
            log.append("Old session")
            let id = UUID(), tabID = UUID()
            let tab: [String: Any] = ["id": tabID.uuidString, "kind": "normal", "url": ["relative": "https://example.com/"], "title": "Example"]   // URL as PropertyListEncoder writes it
            let old: [String: Any] = ["version": 1, "windows": [[
                "favorites": [], "currentSpace": 1, "spaces": [
                    ["id": UUID().uuidString, "name": "Personal", "icon": "person.fill",
                     "theme": ["primary": "#ECECEC"], "pinned": [], "tabs": []],
                    ["id": id.uuidString, "name": "Pink", "icon": "heart.fill",
                     "theme": ["primary": "#C9868A", "secondary": "#F6E1C3", "intensity": 0.6, "grain": false, "translucent": true],
                     "pinned": [], "tabs": [tab], "selected": tabID.uuidString],
                ]]]]
            guard let data = try? PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0) else {
                check(false, "old session encodes"); return
            }
            let record: SessionRecord
            do { record = try PropertyListDecoder().decode(SessionRecord.self, from: data) } catch {
                check(false, "old session decodes (\(error))"); return
            }
            guard let window = record.windows.first, let app = NSApp.delegate as? AppDelegate else { check(false, "old session window"); return }
            let controller = app.openWindow(model: BrowserModel(record: window))
            let model = controller.model
            guard let restored = controller.chrome as? ArcChrome else { check(false, "old session opens in the Vertical layout"); return }
            restored.root.layoutSubtreeIfNeeded()
            check(model.spaces.map(\.name) == ["Personal", "Pink"] && model.currentSpace.id == id
                  && model.currentSpace.tabs.first?.id == tabID && model.selectedTab?.id == tabID,
                  "old session with a colored space theme loads: spaces, tabs, selection")
            check(model.currentSpace.theme == SpaceTheme(primary: "#C9868A", secondary: "#F6E1C3")
                  && model.record.spaces[1].theme.primary == "#C9868A", "…its stored theme is kept (round-trips)")
            check(restored.palette == ArcPalette.make(dark: restored.root.effectiveAppearance.arcIsDark),
                  "…and the chrome stays neutral")
            controller.window?.close()
        }

        func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 6, then: @escaping (Bool) -> Void) {
            if condition() { then(true); return }
            if timeout <= 0 { then(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.waitFor(condition, timeout: timeout - 0.05, then: then) }
        }

        /// White chrome behind a light page, black behind a dark one, in either color mode.
        func pageTone(_ done: @escaping () -> Void) {
            log.append("Page tone")
            let c = arc, m = c.model
            guard let window = c.controller.window else { check(false, "window"); done(); return }
            let savedAppearance = window.appearance
            window.appearance = NSAppearance(named: .aqua)
            c.dismissCommandBar(restoreFocus: false)
            check(ArcPageTone.counts(URL(string: "kite://settings")) && !ArcPageTone.counts(URL(string: "kite://about"))
                  && !ArcPageTone.counts(nil) && !ArcPageTone.counts(URL(string: "about:blank"))
                  && ArcPageTone.counts(URL(string: "https://example.com/")),
                  "kite://settings counts for sidebar colors; other kite://, about: and empty tabs follow the color mode")
            let dark = m.newTab(url: ArcDesignShot.page("Dark News", background: "#101820", theme: "#101820"), select: true)
            let light = m.newTab(url: ArcDesignShot.page("White Page", background: "#ffffff"), select: false)
            let night = m.newTab(url: ArcDesignShot.page("No Theme Color", background: "#1d1d1f"), select: false)
            let finish = {
                for tab in [dark, light, night] where m.contains(tab) { m.close(tab) }
                window.appearance = savedAppearance
                c.applyAppearanceMode()
                done()
            }
            waitFor({ !dark.isLoading && dark.webView?.themeColor != nil && c.pageTone.isDark == true }) { ok in
                self.check(ok && c.palette == .dark, "light mode, dark <meta theme-color>: black chrome")
                self.check(c.sidebar.effectiveAppearance.arcIsDark, "…light ink")
                self.barLooks(c, dark: true, "dark page in light mode")
                m.select(light)
                self.check(c.palette == .dark, "switching to a tab not measured yet keeps the look (no flash)")
                self.waitFor({ !light.isLoading && light.webView != nil && c.pageTone.isDark == false }) { ok in
                    self.check(ok && c.palette == .light && !c.sidebar.effectiveAppearance.arcIsDark,
                               "white page without theme-color: sampled from its top band → white chrome, dark ink")
                    let ms = c.pageTone.lastSampleDuration * 1000
                    self.check(c.pageTone.sampleCount >= 1 && ms < 100,
                               "sampling is cheap: \(String(format: "%.1f", ms)) ms, \(c.pageTone.sampleCount) snapshot(s)")
                    self.barLooks(c, dark: false, "white page")
                    let samples = c.pageTone.sampleCount
                    m.select(dark)
                    self.check(c.palette == .dark, "tab switch: the look follows at once")
                    m.select(light)
                    self.check(c.palette == .light && c.pageTone.sampleCount == samples, "…and back, from the cache (no new snapshot)")
                    m.select(night)
                    self.waitFor({ !night.isLoading && night.webView != nil && c.pageTone.isDark == true }) { ok in
                        self.check(ok && c.palette == .dark, "dark page without theme-color: sampled dark → black chrome")
                        // The page changing its theme-color (KVO, no polling).
                        m.select(dark)
                        dark.webView?.evaluateJavaScript("document.querySelector('meta[name=theme-color]').content = '#f4e7c5'")
                        self.waitFor({ c.pageTone.isDark == false }) { ok in
                            self.check(ok && c.palette == .light, "the page changing its theme-color to a light one: white chrome")
                            let empty = m.newTab(url: nil, select: true)
                            self.check(c.pageTone.isDark == nil && c.palette == .light, "an empty tab follows the color mode (light)")
                            window.appearance = NSAppearance(named: .darkAqua)
                            self.check(c.palette == .dark && c.sharedStyle.panelAppearance?.arcIsDark == true,
                                       "…and in dark mode: black chrome")
                            m.close(empty)
                            m.select(light)
                            self.waitFor({ c.pageTone.isDark == false }) { ok in
                                self.check(ok && c.palette == .light && !c.sidebar.effectiveAppearance.arcIsDark,
                                           "dark mode, white page: white chrome")
                                self.barLooks(c, dark: false, "white page in dark mode")
                                m.select(night)
                                self.waitFor({ c.pageTone.isDark == true }) { ok in
                                    self.check(ok && c.palette == .dark, "dark mode, dark page: black chrome")
                                    finish()
                                }
                            }
                        }
                    }
                }
            }
        }

        /// A long list dissolves under the address bar and above the bottom bar, and is whole at its ends.
        func edgeFade() {
            let added = (0..<40).map { _ in model.newTab(url: nil, select: false) }
            layout()
            let view = spaceView, clip = view.scrollView.contentView
            func scroll(_ y: CGFloat) { clip.scroll(to: NSPoint(x: 0, y: y)); view.scrollView.reflectScrolledClipView(clip) }
            let end = view.scrollView.documentView!.frame.height - clip.bounds.height
            scroll(0)
            check(end > 100 && view.fadeStrength == (0, 1), "fade: the top of the list is whole, more below fades (\(view.fadeStrength))")
            scroll(ArcSpaceView.fadeLength / 2)
            check(view.fadeStrength.top == 0.5, "fade: it comes in with the scroll (\(view.fadeStrength.top))")
            scroll(end / 2)
            check(view.fadeStrength == (1, 1) && view.layer?.mask != nil, "fade: rows dissolve at both ends in the middle")
            scroll(end)
            check(view.fadeStrength == (1, 0), "fade: the end of the list is whole (\(view.fadeStrength))")
            for tab in added { model.close(tab) }
            scroll(0)
            layout()
            let fits = view.scrollView.documentView!.frame.height <= clip.bounds.height
            check(!fits || view.layer?.mask == nil, "fade: none on a list that fits")
        }

        func pointAboveDivider() -> NSPoint {
            guard let divider = spaceView.testDividerFrame else { return .zero }
            let p = NSPoint(x: divider.midX, y: divider.minY + 6)
            return sidebar.convert(p, from: spaceView.scrollView.documentView)
        }
    }
}

#endif
