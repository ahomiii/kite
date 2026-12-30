#if DEBUG
import AppKit
import WebKit

/// Regression tests: the Horizontal layout's toolbar, strip, bubbles and menus.
extension TabsRegression {
    static let horizontal: [RegressionCase] = [
        RegressionCase("022e89f2 toolbar-gaps", "The toolbar's icons were unevenly spaced") { t in
            guard let (window, chrome) = t.horizontal(), let bar = chrome.toolbar else { return }
            window.model.newTab(url: nil)
            t.setDefault(VideoDownloadPrefs.enabledKey, true)
            for shown in [true, false] {
                t.setDefault("showVideoDownloadButton", shown)
                bar.needsLayout = true
                t.layout(window)
                let row = [bar.videoDownload, bar.searchTabs, bar.back, bar.forward, bar.reload, bar.star].filter { !$0.isHidden }.map(\.frame)
                t.equal(row.count, shown ? 6 : 5, "buttons")
                let gaps = zip(row.dropFirst(), row).map { $0.minX - $1.maxX }
                t.check(gaps.max()! - gaps.min()! <= 1 && gaps.min()! >= 0, "equal gaps", "\(gaps)")
            }
        },
        RegressionCase("15a251a5 bubble-again", "A bubble opened again while it was open ran the new opening's close action at once") { t in
            let window = t.window(), bubble = BubbleWindow()
            guard let parent = window.window else { t.check(false, "window"); return }
            t.afterwards { bubble.onClose = nil; bubble.dismiss() }
            var closed: [String] = []
            @MainActor func show(_ name: String) {
                bubble.onClose = { closed.append(name) }
                bubble.show(NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 40)), at: NSRect(origin: parent.frame.origin, size: NSSize(width: 20, height: 20)),
                            in: parent, alignment: .leading)
            }
            @MainActor func resize() async -> Bool {
                NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: parent)
                return await t.until(1) { !bubble.isShown }
            }
            show("first")
            show("second")
            t.equal(closed, [], "opening it again closes nothing")
            t.check(await resize(), "the window's resize closes it")
            t.equal(closed, ["second"], "its own close action ran, once")
            show("third")
            t.check(bubble.isShown, "it opens after closing")
            t.check(await resize(), "and the window closes it again")
            t.equal(closed, ["second", "third"], "each opening closed once")
        },
        RegressionCase("15a251a5 voiceover", "VoiceOver could not read or press bookmarks, panel rows and the New Tab button") { t in
            let port = await t.pages("<title>Heron</title>")
            guard let (window, chrome) = t.horizontal() else { return }
            let marked = URL(string: "http://127.0.0.1:\(port)/marked")!
            BookmarkStore.shared.add(url: marked, title: "Walrus")
            t.afterwards { BookmarkStore.shared.remove(url: marked) }
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            t.layout(window)
            // The bookmarks bar.
            let bookmark = chrome.bookmarksBar.subviews.first { $0.accessibilityLabel() == "Walrus" }
            t.check(bookmark?.accessibilityRole() == .button, "a bookmark is a button with its name")
            t.check(bookmark?.accessibilityPerformPress() == true, "it can be pressed")
            t.check(await t.until { tab.committedURL?.path == "/marked" }, "the press opens the bookmark")
            t.check(await t.until { tab.title == "Heron" }, "the page's title arrives")   // Chromium: after the commit
            // The strip's New Tab button.
            let plus = chrome.strip.accessibilityChildren()?.last as? NSView
            t.equal(plus?.accessibilityLabel(), "New Tab", "the button's name")
            t.check(plus?.accessibilityPerformPress() == true && window.model.allTabs.count == 2, "pressing it opens a tab")
            // A bubble's rows.
            TabSearchPanel.shared.show(controller: window, anchor: nil)
            t.afterwards { TabSearchPanel.shared.testDismiss() }
            let row = rows(of: window, t).first { $0.accessibilityLabel() == "Heron" }
            t.check(row?.accessibilityRole() == .button, "a row of tab search is a button with the page's name")
            t.check(row?.accessibilityPerformPress() == true && window.model.selectedTab === tab, "pressing it shows the tab")
        },
        RegressionCase("3e99f4f2 hover-card-delay", "The tab hover card came after twice its delay") { t in
            guard let (window, chrome) = t.horizontal(), let strip = chrome.strip else { return }
            let tab = t.sleepers(["Otter"], in: window)[0]
            window.model.move(tab, to: .pinned, index: 0)
            t.layout(window)
            guard let frame = strip.frame(of: tab) else { t.check(false, "the tab is in the strip"); return }
            await t.sleep(0.35)   // a card that was just up comes back without a delay
            t.afterwards { HoverCard.shared.show(nil, anchor: nil) }
            // Timers of the same queue: a busy Mac delays them all alike. A strip of pinned tabs waits 0.3 s.
            let delay = BraveTabStrip.hoverDelay(width: 38, pinned: 38, standard: 248)
            var early: Bool?, late: Bool?
            let shows = { HoverCard.shared.shownTabForTesting === tab }
            strip.mouseMoved(with: t.mouse(.mouseMoved, at: NSPoint(x: frame.midX, y: frame.midY), in: strip))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay * 0.6) { early = shows() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay * 1.8) { late = shows() }
            _ = await t.until(3) { late != nil }
            t.equal(early, false, "not before the delay")
            t.equal(late, true, "there soon after it")
        },
        RegressionCase("3e99f4f2 closed-new-tab", "A closed New Tab page had no title in tab search and the History menu") { t in
            guard let (window, _) = t.horizontal() else { return }
            let page = t.sleepers(["Badger"], in: window)[0]
            let empty = window.model.newTab(url: nil, select: false)
            window.model.close(empty)
            guard let menu = AppMenu.historyItem(window).submenu else { t.check(false, "History menu"); return }
            menu.delegate?.menuNeedsUpdate?(menu)
            let after = menu.items.drop { $0.title != "Recently closed" }.dropFirst().prefix { !$0.isSeparatorItem }
            t.equal(after.map(\.title), ["New Tab"], "History ▸ Recently closed")
            TabSearchPanel.shared.show(controller: window, anchor: nil)
            t.afterwards { TabSearchPanel.shared.testDismiss() }
            t.equal(rows(of: window, t).map { $0.accessibilityLabel() ?? "" }, [page.displayTitle, "New Tab"], "tab search")
        },
        RegressionCase("d9a92eb3 group-separator", "A stray separator showed before a collapsed group's chip") { t in
            guard let (window, chrome) = t.horizontal(), let strip = chrome.strip else { return }
            let model = window.model
            let tabs = t.sleepers(["Ant", "Bee", "Cow", "Dog", "Elk"], in: window)
            model.newTab(url: nil)
            let group = model.createGroup(with: [tabs[2], tabs[3]], title: "Group")
            t.layout(window)
            t.equal(strip.layers[tabs[1].id]?.showsSeparator, false, "none before an open group")
            model.setCollapsed(group, true)
            t.layout(window)
            t.equal(strip.layers[tabs[0].id]?.showsSeparator, true, "one between two tabs")
            t.equal(strip.layers[tabs[1].id]?.showsSeparator, false, "none before a collapsed group")
        },
        RegressionCase("f5f7308d sleeping-icon", "Tabs that hadn't loaded yet showed no icon in the strip") { t in
            guard let (window, chrome) = t.horizontal(), let strip = chrome.strip else { return }
            let host = "gull.kite-regression.example"
            t.check(FaviconStore.storeImported(t.icon(.red), host: host), "an icon is stored")
            FaviconStore.shared.iconsImported()
            t.afterwards {
                try? FileManager.default.removeItem(at: FaviconStore.shared.folderForTesting.appendingPathComponent(host + ".rgba"))
                FaviconStore.shared.trimMemory()
            }
            let tab = Tab(url: URL(string: "https://\(host)/"), title: "Gull")   // never loaded here
            window.model.insert(tab, select: false)
            window.model.newTab(url: nil)
            t.layout(window)
            guard let layer = strip.layers[tab.id] else { t.check(false, "the tab is in the strip"); return }
            t.check(!tab.isLive && layer.isFilled, "asleep, and on screen")
            let shown = (layer.sublayers ?? []).filter { !$0.isHidden && $0.opacity > 0 && $0.contents != nil }
            let image = shown.first.flatMap { $0.contents }.map { $0 as! CGImage }
            t.equal(t.firstPixel(image), [255, 0, 0, 255], "its site's icon")
        },
        RegressionCase("c599258e blank-icon", "Some sites' tabs had an invisible icon") { t in
            let blank = t.icon(.clear), red = t.icon(.red)
            guard let (_, port) = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                switch path {
                case "/blank.png": (response.type, response.body) = ("image/png", blank)
                case "/favicon.ico": (response.type, response.body) = ("image/png", red)
                default: response.body = Data("<!doctype html><link rel=icon href=/blank.png><title>p</title>".utf8)
                }
                return response
            }) else { return }
            let file = FaviconStore.shared.folderForTesting.appendingPathComponent("localhost.rgba")
            let forget = { try? FileManager.default.removeItem(at: file); FaviconStore.shared.trimMemory() }
            forget()
            t.afterwards { _ = forget() }
            // One that an older Kite kept counts for nothing.
            try? Data(count: FaviconStore.rawByteCount).write(to: file)
            t.check(FaviconStore.shared.cachedIcon(for: URL(string: "http://localhost/")) == nil, "a stored blank icon isn't shown")
            forget()
            let window = t.window()
            guard let tab = await t.tab("http://localhost:\(port)/", in: window) else { return }
            t.check(await t.until(4) { tab.favicon != nil }, "the tab gets an icon")
            t.equal(t.firstPixel(tab.favicon?.cgImage(forProposedRect: nil, context: nil, hints: nil)), [255, 0, 0, 255], "the site's other icon, not the blank one")
        },
        RegressionCase("ac3156fa one-group-menu", "A tab group had two different menus, depending on where it was clicked") { t in
            var opened: [NSMenu] = []
            let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                MainActor.assumeIsolated { if let menu = note.object as? NSMenu { opened.append(menu) } }
            }
            t.afterwards { NotificationCenter.default.removeObserver(observer) }
            @MainActor func titles(_ menu: NSMenu?) -> [String] { menu?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? [] }
            @MainActor func check(_ place: String, _ group: TabGroup, _ window: BrowserWindowController, _ act: () -> NSMenu?) {
                opened = []
                let menu = act() ?? opened.first
                t.equal(titles(menu), titles(TabGroupMenu.make(for: group, in: window)), "\(place): the group menu")
                t.check(menu?.items.contains { $0.view is TabGroupColorRow } == true, "\(place): with the colors")
                t.check(!NSApp.windows.contains { $0 is BubbleWindow && $0.isVisible }, "\(place): no bubble")
            }
            guard let (window, chrome) = t.horizontal(), let strip = chrome.strip else { return }
            let group = window.model.createGroup(with: t.sleepers(["Ant", "Bee"], in: window), title: "Group")
            window.model.newTab(url: nil)
            t.layout(window)
            guard let chip = strip.frame(ofHeader: group.id) else { t.check(false, "the chip"); return }
            check("chip, right click", group, window) { strip.rightMouseDown(with: t.mouse(.rightMouseDown, at: NSPoint(x: chip.midX, y: chip.midY), in: strip)); return nil }
            check("chip, Group Options", group, window) {
                let element = strip.accessibilityChildren()?.compactMap { $0 as? BraveLayerButtonAccessibility }.first
                _ = element?.accessibilityCustomActions()?.first { $0.name == "Group Options" }?.handler?()
                return nil
            }
            t.use(.arc)
            t.layout(window)
            guard let header = (window.chrome as? ArcChrome)?.sidebar.currentSpace?.groupHeader(for: group) else { t.check(false, "the header"); return }
            check("header, right click", group, window) { header.menu(for: t.mouse(.rightMouseDown, at: .zero, in: header)) }
            check("header, Group Options", group, window) { _ = header.chip.accessibilityPerformShowMenu(); return nil }
        },
        RegressionCase("b5d84686 host-www", "The site www.com was shown as com") { t in
            @MainActor func shown(_ url: String) -> String { URLDisplay.parts(URL(string: url)!).text }
            t.equal(shown("https://www.com/a"), "www.com/a", "www.com")
            t.equal(shown("http://www.localhost:8080/"), "www.localhost:8080", "www.localhost")
            t.equal(shown("https://www.example.com/"), "example.com", "www.example.com")
            t.equal(URL(string: "https://www.com/")!.arcDisplayHost, "www.com", "the sidebar's address")
        },
    ]

    /// The rows of the bubble over `window`, top to bottom.
    private static func rows(of window: BrowserWindowController, _ t: RegressionTest) -> [HoverRow] {
        (window.window?.childWindows ?? []).flatMap { t.views(HoverRow.self, in: $0.contentView) }
    }
}
#endif
