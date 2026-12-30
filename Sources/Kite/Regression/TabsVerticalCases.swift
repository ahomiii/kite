#if DEBUG
import AppKit
import WebKit

/// Regression tests: the Vertical layout's sidebar, menus, page colors and groups.
extension TabsRegression {
    static let vertical: [RegressionCase] = [
        RegressionCase("539640ee empty-window", "With no tab open the window showed a bare page and a blank tab") { t in
            guard let (window, _) = t.vertical() else { return }
            // Horizontal opens a blank tab in an empty window; back in Vertical it goes again.
            Preferences.shared.interface = .brave
            t.equal(window.model.allTabs.count, 1, "Horizontal shows a new tab page")
            Preferences.shared.interface = .arc
            guard let chrome = window.chrome as? ArcChrome else { t.check(false, "Vertical again"); return }
            t.layout(window)
            t.check(window.model.allTabs.isEmpty && window.model.selectedTab == nil, "the blank tab is gone")
            let card = chrome.card, picture = card.layer?.sublayers?.first
            t.check(card.showsPicture && picture?.isHidden == false, "the page card shows the picture")
            t.check(!card.bounds.isEmpty && picture?.frame == card.bounds, "all over the card", "\(picture?.frame ?? .zero) in \(card.bounds)")
            // The same once the last page closes.
            let tab = window.model.newTab(url: URL(string: "about:blank#page"))
            t.check(!card.showsPicture, "a page takes its place")
            window.model.close(tab)
            t.check(card.showsPicture && window.model.selectedTab == nil, "closing the last tab brings it back")
        },
        RegressionCase("54e66bb0 bright-middle", "Something bright in the middle of a dark page turned the whole sidebar bright") { t in
            let port = await t.pages("""
            <!doctype html><style>body{margin:0;background:#000}div{position:fixed;left:20%;right:0;top:0;bottom:0;background:#fff}</style><div></div>
            """)
            guard let (window, chrome) = t.vertical() else { return }
            pageColors(t)
            t.check(!chrome.palette.isDark || chrome.root.effectiveAppearance.arcIsDark, "no page: the system's look")
            guard await t.tab("http://127.0.0.1:\(port)/", in: window) != nil else { return }
            t.check(await t.until(4) { chrome.palette.isDark && chrome.pageInk.rows.allSatisfy { $0.near(ArcRGB(gray: 0)) } },
                    "the sidebar takes the black beside it", "\(chrome.pageInk.rows.first.map { "\($0)" } ?? "no rows")")
        },
        RegressionCase("82ab147d dark-switch", "The sidebar didn't follow turning Force dark mode on or off") { t in
            let port = await t.pages("<!doctype html><style>body{margin:0;background:#fff}</style>Page")
            let dark = WebsiteDarkMode.enabled
            t.afterwards { WebsiteDarkMode.setEnabled(dark) }
            WebsiteDarkMode.setEnabled(false)
            guard let (window, chrome) = t.vertical() else { return }
            pageColors(t)
            guard await t.tab("http://127.0.0.1:\(port)/", in: window) != nil else { return }
            t.check(await t.until(3) { !chrome.palette.isDark && chrome.pageInk.rows.first?.near(ArcRGB(gray: 1)) == true }, "a white page: a light sidebar")
            await t.sleep(0.5)   // the readings after the load are done
            WebsiteDarkMode.setEnabled(true)
            t.check(chrome.palette.isDark, "dark mode on: dark at once")
            await t.sleep(0.5)
            WebsiteDarkMode.setEnabled(false)
            t.check(await t.until(1) { !chrome.palette.isDark }, "off again: light")
        },
        RegressionCase("d3175e7a dark-ground", "With Force dark mode the sidebar kept the site's light colors") { t in
            let port = await t.pages("<!doctype html><style>body{margin:0;background:#fff}</style>Page")
            let dark = WebsiteDarkMode.enabled
            t.afterwards { WebsiteDarkMode.setEnabled(dark) }
            guard let (window, chrome) = t.vertical() else { return }
            pageColors(t)
            WebsiteDarkMode.setEnabled(true)
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let page = tab.webView else { return }
            await t.sleep(0.3)
            chrome.pageInk.edgeRead(Array(repeating: ArcRGB(0.9, 0.95, 1), count: ArcGlassRead.rowCount), in: page)
            let rows = chrome.pageInk.rows
            t.check(!rows.isEmpty && rows.allSatisfy { $0.level < 0.3 }, "the page's light blue counts as dark", "level \(rows.first?.level ?? -1)")
            t.check(rows.allSatisfy { $0.b >= $0.r }, "and keeps its hue")
        },
        RegressionCase("63761a26 closed-tab-menu", "A tab its page closed came back when an item of its open menu was chosen") { t in
            guard let (window, chrome) = t.vertical() else { return }
            let model = window.model, tabs = t.sleepers(["Ant", "Bee"], in: window)
            let menu = chrome.contextMenu(for: tabs[0])
            model.close(tabs[0])
            for title in ["Pin Tab", "Close Tab", "Duplicate", "Archive Tab", "New Group"] {
                t.choose(title, in: menu)
                t.check(model.allTabs == [tabs[1]], "\(title) does nothing", "\(model.allTabs.count) tabs")
                t.equal(model.recentlyClosed.count, 1, "\(title): closed once")
                t.check(model.liveGroups.isEmpty, "\(title): no group")
            }
        },
        RegressionCase("63761a26 back-menu", "A page chosen from the sidebar's Back menu didn't change the address, and loaded again although it was kept", engine: .webkit) { t in
            guard let (server, port) = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<!doctype html><title>\(path)</title>".utf8)
                return response
            }) else { return }
            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            let mode = Preferences.shared.performanceMode
            Preferences.shared.performanceMode = .performance
            t.afterwards { Preferences.shared.performanceMode = mode; Preloader.shared.dropAll() }
            HistoryStore.shared.recordVisit(url: url("/seed"), title: "seed")
            guard let (window, chrome) = t.vertical(), let tab = await t.tab(url("/one").absoluteString, in: window) else { return }
            @MainActor func choose(_ path: String) {
                guard let item = chrome.sidebar.backButton.menuProvider?()?.items.first(where: { ($0.representedObject as? Tab.HistoryItem)?.url.path == path }),
                      let action = item.action else { t.check(false, "\(path) in the Back menu"); return }
                NSApp.sendAction(action, to: item.target, from: item)
            }
            tab.load(url("/two"))
            _ = await t.until { tab.committedURL?.path == "/two" && tab.webView?.isLoading == false }
            // The next page was loaded ahead of time: the tab takes it over and keeps /two as it is.
            let preloader = Preloader.shared
            preloader.preloadPages([url("/three")], in: window.model, loadFirst: true, isSearch: false)
            let ahead = await t.until(5) { preloader.page?.url == url("/three") && preloader.page?.host.webView?.isLoading == false && server.hits("/three") == 1 }
            guard t.check(ahead, "a page loads ahead of time") else { return }
            let two = tab.webView
            tab.load(url("/three"))
            guard t.check(await t.until(3) { tab.committedURL?.path == "/three" && tab.hasParkedBack }, "the page left is kept") else { return }
            choose("/two")
            t.check(tab.webView === two, "the kept page is back at once")
            t.equal(tab.displayURL?.path, "/two", "its address too")
            t.equal(server.hits("/two"), 1, "without loading it again")
            choose("/one")
            t.check(tab.userNavigationPending, "going back counts as the user's: its address shows before it loads")
            t.check(await t.until(3) { tab.committedURL?.path == "/one" }, "the page comes")
        },
        RegressionCase("894994f0 group-order", "Move Group to New Window reversed the group's tabs") { t in
            guard let (window, _) = t.vertical() else { return }
            let model = window.model, tabs = t.sleepers(["Ant", "Bee", "Cow", "Dog"], in: window)
            let group = model.createGroup(with: Array(tabs[0...2]), title: "Group")
            let order = model.tabs(in: group)
            t.choose("New Window", in: TabGroupMenu.make(for: group, in: window))
            guard let moved = t.app.windows.first(where: { $0.model !== model && $0.model.contains(tabs[0]) }) else { t.check(false, "a new window"); return }
            t.afterwards { moved.window?.close() }
            t.equal(order.count, 3, "tabs in the group")
            t.equal(moved.model.currentSpace.tabs.map(\.title), order.map(\.title), "the same order")
            t.equal(moved.model.liveGroups.map { moved.model.tabs(in: $0).map(\.title) }, [order.map(\.title)], "in one group")
        },
        RegressionCase("8f0bf5d2 clear-groups", "Clear closed the tabs in named groups") { t in
            guard let (window, _) = t.vertical() else { return }
            let model = window.model, tabs = t.sleepers(["Ant", "Bee", "Cow", "Dog", "Elk"], in: window)
            let group = model.createGroup(with: [tabs[1], tabs[2]], title: "Kept")
            window.clearUnpinnedTabs(nil)
            t.equal(Set(model.allTabs.map(\.title)), ["Bee", "Cow"], "only the group's tabs stay")
            t.check(model.liveGroups.first === group && model.tabs(in: group).count == 2, "in their group")
        },
        RegressionCase("b5d84686 menu-after-chrome", "Choosing an item of a sidebar menu whose window had closed crashed Kite") { t in
            var menus: [(NSMenu, [String])] = []
            weak var gone: ArcChrome?
            guard let window = t.vertical()?.window else { return }
            let model = window.model, tabs = t.sleepers(["Ant", "Bee"], in: window)
            autoreleasepool {
                guard let chrome = window.chrome as? ArcChrome else { return }
                gone = chrome
                model.addSpace(name: "Second", icon: "star.fill")
                model.selectSpace(at: 0)
                let folder = model.arcNewFolder(named: "Folder")
                model.select(tabs[1])
                menus = [(chrome.contextMenu(for: tabs[0]), ["Duplicate", "Pin Tab", "New Group", "Sleep Other Tabs", "Archive Tab", "Close Tab", "Close Other Tabs"]),
                         (chrome.spaceMenu(for: model.spaces[0]), ["Rename Space", "Edit Space…", "Move Right", "Delete Space"]),
                         (chrome.folderMenu(for: folder), ["Rename Folder", "Collapse Folder", "New Folder", "Ungroup (Keep Tabs)", "Delete Folder"]),
                         (chrome.siteControlsMenu(), ["Zoom In", "Actual Size"]), (chrome.plusMenu(), ["New Tab", "New Folder", "New Split View", "New Space…"])]
            }
            Preferences.shared.interface = .brave
            guard t.check(await t.until(4) { gone == nil }, "the sidebar's chrome is gone") else { return }
            let before = model.allTabs.count
            for (menu, titles) in menus { for title in titles { t.choose(title, in: menu) } }
            t.check(model.allTabs.count == before && model.spaces.count == 2 && model.currentSpace.folders.count == 1, "nothing happens")
        },
        RegressionCase("b5d84686 icon-button-press", "VoiceOver couldn't press the sidebar's icon buttons") { t in
            guard let (server, port) = await t.server({ _, _ in SelfTestHTTPServer.Response() }) else { return }
            guard let (window, chrome) = t.vertical(), let tab = await t.tab("http://127.0.0.1:\(port)/page", in: window) else { return }
            let reload = chrome.sidebar.reloadButton
            t.check(await t.until(2) { reload.isEnabled && !tab.isLoading }, "Reload is on")
            t.check(reload.accessibilityPerformPress(), "it can be pressed")
            t.check(await t.until(3) { server.hits("/page") == 2 }, "the page loads again", "\(server.hits("/page"))")
            t.check(!chrome.sidebar.forwardButton.isEnabled && !chrome.sidebar.forwardButton.accessibilityPerformPress(), "a disabled one can't")
        },
        RegressionCase("f5e3fc4c editor-outlives", "Kite crashed when the space editor outlived a layout switch") { t in
            weak var gone: ArcChrome?
            var editor: ArcSpaceEditor?
            guard let window = t.vertical()?.window else { return }
            autoreleasepool {
                gone = window.chrome as? ArcChrome
                gone?.showSpaceEditor(for: window.model.currentSpace)
                editor = NSApp.windows.compactMap { $0.contentViewController as? ArcSpaceEditor }.first
            }
            // A split on screen while the layout changes.
            let tabs = t.sleepers(["Ant", "Bee"], in: window)
            window.splits.makeSplit(tabs[0], tabs[1], focus: tabs[0])
            guard let editor else { t.check(false, "the editor is open"); return }
            let color = window.model.currentSpace.color
            Preferences.shared.interface = .brave
            t.check(await t.until(1) { editor.popover?.isShown != true }, "the editor closes with its layout")
            guard t.check(await t.until(4) { gone == nil }, "the sidebar's chrome is gone") else { return }
            editor.choose(SpaceColor.allCases.first { $0 != color }!)
            editor.testDone()
            editor.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
            t.equal(window.model.currentSpace.color, color, "its buttons do nothing any more")
            t.check(window.splits.visible?.tabs == tabs, "the split stays")
            Preferences.shared.interface = .arc
            t.layout(window)
            t.check(window.webContainer.pageView === window.splits.view, "also back in Vertical")
        },
        RegressionCase("dec30 name-a-space", "A new space couldn't be named: the first letter went to the page behind the popover") { t in
            guard let (server, port) = await t.server({ _, _ in SelfTestHTTPServer.Response() }) else { return }
            _ = server
            guard let (window, chrome) = t.vertical(), await t.tab("http://127.0.0.1:\(port)/page", in: window) != nil,
                  let host = window.window, let page = window.keyboardPage else { t.check(false, "a page"); return }
            chrome.showSpaceEditor(for: nil)
            guard let editor = NSApp.windows.compactMap({ $0.contentViewController as? ArcSpaceEditor }).first,
                  let popover = editor.view.window else { t.check(false, "the editor is open"); return }
            t.check(await t.until(2) { popover.firstResponder is NSText }, "its name field is being edited")
            // What AppKit answers as the browser window's first responder while the popover has the keyboard.
            t.check(window.keepsKeyboardFocus(popover.firstResponder, in: host), "a key press leaves the keyboard there")
            let stray = NSTextField(frame: .zero)
            t.check(!window.keepsKeyboardFocus(stray, in: host) && window.keepsKeyboardFocus(page is ChromiumWebView ? host.firstResponder : page, in: host),
                    "everything else as before")
            editor.popover?.close()
            t.check(await t.until(2) { !popover.isVisible }, "it closes")
        },
        RegressionCase("fefa830a drag-only-tab", "Dragging a group's only tab made the group's header vanish") { t in
            guard let (window, chrome) = t.vertical() else { return }
            let tabs = t.sleepers(["Ant", "Bee", "Cow"], in: window)
            let group = window.model.createGroup(with: [tabs[1]], title: "Alone")
            t.layout(window)
            guard let header = chrome.sidebar.currentSpace?.groupHeader(for: group) else { t.check(false, "the header"); return }
            let frame = header.frame
            chrome.dragBegan(tabs[1])
            t.layout(window)
            let during = chrome.sidebar.currentSpace?.groupHeader(for: group)
            t.check(during === header && !header.isHidden && header.alphaValue > 0 && header.superview != nil, "the header stays during the drag")
            t.equal(header.frame, frame, "in its place")
            chrome.dragEnded()
            t.layout(window)
            t.check(window.model.tabs(in: group) == [tabs[1]] && chrome.sidebar.currentSpace?.groupHeader(for: group) === header, "and after it")
        },
    ]

    /// Settings ▸ Sidebar color ▸ Page colors, for this case.
    private static func pageColors(_ t: RegressionTest) {
        func set(_ color: ArcSidebarColor) {
            Preferences.shared.arcSidebarColor = color
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }
        let before = Preferences.shared.arcSidebarColor
        t.afterwards { set(before) }
        set(.page)
    }
}
#endif
