import UIKit

/// Hardware-keyboard shortcuts: Safari's set. On iPad they live in the menu bar
/// (iPadOS 26) and the ⌘-hold shortcut overlay, built from `buildMenu(with:)`; on iPhone
/// (no menu bar) the browser returns them as `keyCommands`. Every command goes up the
/// responder chain to `BrowserViewController` (the window's root), so it works from the
/// page, the address field or the start page.
@MainActor
enum KeyCommands {
    // MARK: Commands

    private static func command(_ title: String, _ action: Selector, _ input: String, _ modifiers: UIKeyModifierFlags = .command,
                                image: String? = nil, propertyList: Any? = nil, discoverable: String? = nil) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, image: image.flatMap { UIImage(systemName: $0) }, action: action, input: input,
                                   modifierFlags: modifiers, propertyList: propertyList)
        command.discoverabilityTitle = discoverable ?? title
        return command
    }

    typealias B = BrowserViewController

    static var fileCommands: [UIKeyCommand] {
        [
            command("New Tab", #selector(B.kiteNewTab), "t", image: "plus.square.on.square"),
            command("New Private Tab", #selector(B.kiteNewPrivateTab), "n", [.command, .shift], image: "hand.raised"),
            command("Open Location…", #selector(B.kiteOpenLocation), "l", image: "magnifyingglass"),
        ]
    }

    static var printCommand: UIKeyCommand {
        command("Print…", #selector(B.kitePrint), "p", image: "printer")
    }

    static var closeCommands: [UIKeyCommand] {
        [
            command("Close Tab", #selector(B.kiteCloseTab), "w", image: "xmark"),
            command("Close Other Tabs", #selector(B.kiteCloseOtherTabs), "w", [.command, .alternate], image: "xmark.square"),
            command("Close Window", #selector(B.kiteCloseWindow), "w", [.command, .shift], image: "macwindow"),
        ]
    }

    static var newWindowCommand: UIKeyCommand {
        command("New Window", #selector(B.kiteNewWindow), "n", image: "macwindow.badge.plus")
    }

    static var findCommands: [UIKeyCommand] {
        [command("Find on Page…", #selector(B.kiteFind), "f", image: "doc.text.magnifyingglass")]
    }

    static var viewCommands: [UIKeyCommand] {
        [
            command("Show Sidebar", #selector(B.kiteToggleSidebar), "l", [.command, .shift], image: "sidebar.left"),
            command("Show All Tabs", #selector(B.kiteShowTabOverview), "\\", [.command, .shift], image: "square.on.square"),
            command("Show Reader", #selector(B.kiteReader), "r", [.command, .shift], image: "text.alignleft"),
        ]
    }

    static var reloadCommands: [UIKeyCommand] {
        [
            command("Reload Page", #selector(B.kiteReload), "r", image: "arrow.clockwise"),
            command("Stop", #selector(B.kiteStop), ".", image: "xmark"),
        ]
    }

    static var zoomCommands: [UIKeyCommand] {
        [
            command("Actual Size", #selector(B.kiteActualSize), "0", image: "textformat.size"),
            command("Zoom In", #selector(B.kiteZoomIn), "+", image: "plus.magnifyingglass"),
            command("Zoom Out", #selector(B.kiteZoomOut), "-", image: "minus.magnifyingglass"),
        ]
    }

    /// ⌘= also zooms in (the + key without shift on most layouts), not shown in menus.
    static var hiddenCommands: [UIKeyCommand] {
        // (A command's action + property list must be unique in the menu system.)
        let zoom = command("Zoom In", #selector(B.kiteZoomIn), "=", propertyList: "equals")
        zoom.attributes = .hidden
        let next = command("Show Next Tab", #selector(B.kiteNextTab), "]", [.command, .shift], propertyList: "bracket")
        next.attributes = .hidden
        let previous = command("Show Previous Tab", #selector(B.kitePreviousTab), "[", [.command, .shift], propertyList: "bracket")
        previous.attributes = .hidden
        return [zoom, next, previous]
    }

    static var historyCommands: [UIKeyCommand] {
        [
            command("Back", #selector(B.kiteBack), "[", image: "chevron.backward"),
            command("Forward", #selector(B.kiteForward), "]", image: "chevron.forward"),
            command("Reopen Last Closed Tab", #selector(B.kiteReopenClosedTab), "t", [.command, .shift], image: "arrow.uturn.backward"),
            command("Show All History", #selector(B.kiteShowLibrary), "y", image: "clock", propertyList: "history"),
        ]
    }

    static var bookmarkCommands: [UIKeyCommand] {
        [
            command("Add Bookmark…", #selector(B.kiteAddBookmark), "d", image: "book"),
            command("Add to Reading List", #selector(B.kiteAddToReadingList), "d", [.command, .shift], image: "eyeglasses"),
            command("Show Bookmarks", #selector(B.kiteShowLibrary), "1", [.command, .alternate], image: "book", propertyList: "bookmarks"),
        ]
    }

    static var tabCommands: [UIKeyCommand] {
        var commands = [
            command("Show Previous Tab", #selector(B.kitePreviousTab), "\t", [.control, .shift]),
            command("Show Next Tab", #selector(B.kiteNextTab), "\t", .control),
        ]
        // ⌃Tab would otherwise move keyboard focus.
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        for number in 1...9 {
            let title = number == 9 ? "Show Last Tab" : "Show Tab \(number)"
            commands.append(command(title, #selector(B.kiteSelectTab(_:)), "\(number)", propertyList: number))
        }
        return commands
    }

    static var windowCommands: [UIKeyCommand] {
        [
            command("Move Tab to New Window", #selector(B.kiteMoveTabToNewWindow), "m", [.command, .alternate], image: "macwindow.badge.plus"),
            command("Downloads", #selector(B.kiteShowDownloads), "l", [.command, .alternate], image: "arrow.down.circle"),
        ]
    }

    static var settingsCommand: UIKeyCommand {
        command("Settings…", #selector(B.kiteShowSettings), ",", image: "gearshape")
    }

    /// Everything, for `keyCommands` where there is no menu bar (iPhone with a keyboard).
    static var all: [UIKeyCommand] {
        fileCommands + [newWindowCommand] + closeCommands + [printCommand] + findCommands + viewCommands + reloadCommands + zoomCommands
            + hiddenCommands + historyCommands + bookmarkCommands + tabCommands + windowCommands + [settingsCommand]
    }

    /// Where there is a menu bar (iPad) the menu carries them; elsewhere (an iPhone or an
    /// iPhone Duo with a keyboard, whatever chrome it shows) the browser does.
    static func commands(for browser: BrowserViewController) -> [UIKeyCommand] {
        hasMenuBar ? [] : all
    }

    /// The menu bar and the ⌘-hold overlay built from it exist on iPadOS only.
    static var hasMenuBar: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    // MARK: Menu bar

    private static var usesMainMenuSystem = false

    /// iPadOS 26: the system's own groups Kite replaces (find, sidebar, toolbar,
    /// inspector) are left out; New Window is the system's (⌘N).
    static func install() {
        guard hasMenuBar else { return }
        if #available(iOS 26.0, *) {
            let configuration = UIMainMenuSystem.Configuration()
            configuration.newScenePreference = .included
            configuration.findingPreference = .removed
            configuration.sidebarPreference = .removed
            configuration.toolbarPreference = .removed
            configuration.inspectorPreference = .removed
            configuration.documentPreference = .removed
            usesMainMenuSystem = true
            UIMainMenuSystem.shared.setBuildConfiguration(configuration) { builder in
                MainActor.assumeIsolated { build(builder, systemNewWindow: true) }
            }
        }
    }

    /// Called by the app delegate's `buildMenu(with:)` (before iPadOS 26).
    static func buildMenu(with builder: any UIMenuBuilder) {
        // No menu bar on an iPhone (the browser carries the commands): building one cost
        // ~10 ms on the main thread right after the first frame of every launch.
        guard hasMenuBar, !usesMainMenuSystem, builder.system == .main else { return }
        builder.remove(menu: .find)
        builder.remove(menu: .sidebar)
        build(builder, systemNewWindow: builder.menu(for: .newScene) != nil)
    }

    private static func inline(_ children: [UIMenuElement], _ id: String) -> UIMenu {
        UIMenu(title: "", identifier: UIMenu.Identifier("local.kite.menu.\(id)"), options: .displayInline, children: children)
    }

    private static func build(_ builder: any UIMenuBuilder, systemNewWindow: Bool) {
        func has(_ id: UIMenu.Identifier) -> Bool { builder.menu(for: id) != nil }
        func add(_ menu: UIMenu, atStartOf id: UIMenu.Identifier) { if has(id) { builder.insertChild(menu, atStartOfMenu: id) } }
        func add(_ menu: UIMenu, atEndOf id: UIMenu.Identifier) { if has(id) { builder.insertChild(menu, atEndOfMenu: id) } }

        // Settings… in the app menu.
        if has(.preferences) {
            builder.replaceChildren(ofMenu: .preferences) { _ in [settingsCommand] }
        } else if has(.about) {
            builder.insertSibling(inline([settingsCommand], "settings"), afterMenu: .about)
        }

        // File: new tab / private tab / window, open location, close tab / window.
        var file: [UIMenuElement] = fileCommands
        if !systemNewWindow { file.insert(newWindowCommand, at: 2) }
        if has(.close) {
            builder.replaceChildren(ofMenu: .close) { _ in closeCommands }
        } else {
            add(inline(closeCommands, "close"), atEndOf: .file)
        }
        if has(.print) {
            builder.replaceChildren(ofMenu: .print) { _ in [printCommand] }
        } else {
            add(inline([printCommand], "print"), atEndOf: .file)
        }
        add(inline(file, "new"), atStartOf: .file)

        // Edit: find on page.
        add(inline(findCommands, "find"), atEndOf: .edit)

        // View: sidebar, all tabs, reader, reload, zoom. (Format's Bigger / Smaller would
        // take ⌘+ / ⌘−: page zoom is what a browser means by them.)
        if has(.textSize) { builder.remove(menu: .textSize) }
        add(inline(zoomCommands + hiddenCommands, "zoom"), atStartOf: .view)
        add(inline(reloadCommands, "reload"), atStartOf: .view)
        add(inline(viewCommands, "show"), atStartOf: .view)

        // History and Bookmarks, after View.
        let history = UIMenu(title: "History", identifier: UIMenu.Identifier("local.kite.menu.history"), children: historyCommands)
        let bookmarks = UIMenu(title: "Bookmarks", identifier: UIMenu.Identifier("local.kite.menu.bookmarks"), children: bookmarkCommands)
        let anchor: UIMenu.Identifier = has(.view) ? .view : .edit
        builder.insertSibling(bookmarks, afterMenu: anchor)
        builder.insertSibling(history, afterMenu: anchor)

        // Window: tabs and windows.
        if has(.window) {
            builder.insertChild(inline(windowCommands, "windows"), atStartOfMenu: .window)
            builder.insertChild(inline(tabCommands, "tabs"), atStartOfMenu: .window)
        } else {
            builder.insertSibling(UIMenu(title: "Window", children: [inline(tabCommands, "tabs"), inline(windowCommands, "windows")]),
                                  afterMenu: UIMenu.Identifier("local.kite.menu.bookmarks"))
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "KiteMenuDump"), let root = builder.menu(for: .root) {
            var text = ""
            func dump(_ element: UIMenuElement, _ depth: Int) {
                let pad = String(repeating: "  ", count: depth)
                if let menu = element as? UIMenu {
                    text += "\(pad)[\(menu.title)] \(menu.identifier.rawValue)\n"
                    for child in menu.children { dump(child, depth + 1) }
                } else if let command = element as? UIKeyCommand {
                    text += "\(pad)\(command.title) \(command.modifierFlags.rawValue)+\(command.input ?? "")\n"
                } else if let command = element as? UICommand {
                    text += "\(pad)\(command.title) (\(command.action))\n"
                } else {
                    text += "\(pad)\(element.title)\n"
                }
            }
            dump(root, 0)
            try? text.write(toFile: "/tmp/kite-menu-dump-ipadui.txt", atomically: true, encoding: .utf8)
        }
        #endif
    }

    // MARK: Zoom

    /// Safari's zoom steps.
    static let zoomSteps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func nextZoom(from current: CGFloat, direction: Int) -> CGFloat {
        if direction == 0 { return 1 }
        if direction > 0 { return zoomSteps.first { $0 > current + 0.001 } ?? zoomSteps.last! }
        return zoomSteps.last { $0 < current - 0.001 } ?? zoomSteps.first!
    }
}

// MARK: - Actions (BrowserViewController, reached through the responder chain)

extension BrowserViewController {
    private var padChrome: PadChrome? { chrome as? PadChrome }

    @objc func kiteNewTab() { newTab(isPrivate: false) }
    @objc func kiteNewPrivateTab() { newTab(isPrivate: true) }
    @objc func kiteNewWindow() { newWindow() }
    @objc func kiteOpenLocation() { chrome?.focusAddressBar() }
    @objc func kiteCloseTab() { if let tab = store.selected { store.close(tab) } }
    @objc func kiteCloseOtherTabs() {
        guard let tab = store.selected else { return }
        store.closeOthers(than: tab)   // pinned tabs stay
    }
    @objc func kitePrint() { if let tab = store.selected { Share.print(tab, from: self) } }
    @objc func kiteCloseWindow() { closeWindow() }
    @objc func kiteReopenClosedTab() { store.reopenClosedTab() }
    @objc func kiteReload() { store.selected?.reload() }
    @objc func kiteStop() { store.selected?.stop() }
    @objc func kiteBack() { store.selected?.goBack() }
    @objc func kiteForward() { store.selected?.goForward() }
    @objc func kiteShowTabOverview() { chrome?.showTabOverview() }
    @objc func kiteFind() { Panels.findInPage(self) }
    @objc func kiteReader() { Panels.reader(self) }
    @objc func kiteShowLibrary() { Panels.showLibrary(self) }
    @objc func kiteShowSettings() { Panels.showSettings(self) }
    @objc func kiteShowDownloads() { Panels.showDownloads(self) }
    @objc func kiteZoomIn() { zoom(by: 1) }
    @objc func kiteZoomOut() { zoom(by: -1) }
    @objc func kiteActualSize() { zoom(by: 0) }
    @objc func kiteToggleSidebar() { padChrome.map { $0.setSidebar(open: !$0.isSidebarOpen) } }
    @objc func kiteMoveTabToNewWindow() { if let tab = store.selected { moveToNewWindow(tab) } }

    @objc func kiteAddBookmark() {
        guard let tab = store.selected, let url = tab.url, !tab.isBlank else { return }
        DataSources.addBookmark(tab.title.isEmpty ? tab.displayHost : tab.title, url, false)
    }

    @objc func kiteAddToReadingList() {
        guard let tab = store.selected, let url = tab.url, !tab.isBlank else { return }
        DataSources.addToReadingList(tab.title.isEmpty ? tab.displayHost : tab.title, url)
    }

    @objc func kiteSelectTab(_ sender: UIKeyCommand) {
        guard let number = sender.propertyList as? Int else { return }
        let tabs = store.visibleTabs
        guard !tabs.isEmpty else { return }
        let index = number == 9 ? tabs.count - 1 : number - 1
        if index < tabs.count { store.select(tabs[index]) }
    }

    @objc func kiteNextTab() { cycleTab(by: 1) }
    @objc func kitePreviousTab() { cycleTab(by: -1) }

    private func cycleTab(by delta: Int) {
        let tabs = store.visibleTabs
        guard tabs.count > 1, let selected = store.selected, let index = tabs.firstIndex(where: { $0 === selected }) else { return }
        store.select(tabs[(index + delta + tabs.count) % tabs.count])
    }

    /// ⌘+ / ⌘− / ⌘0: the page's zoom (Safari's steps). `direction` 0: actual size.
    func zoom(by direction: Int) {
        guard let webView = store.selected?.webView else { return }
        webView.pageZoom = KeyCommands.nextZoom(from: webView.pageZoom, direction: direction)
    }

    // Menu state: greyed-out items, Show / Hide Sidebar.
    override func validate(_ command: UICommand) {
        super.validate(command)
        switch command.action {
        case #selector(kiteToggleSidebar):
            command.title = padChrome?.isSidebarOpen == true ? "Hide Sidebar" : "Show Sidebar"
        default: break
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let tab = store.selected
        let hasPage = tab.map { !$0.isBlank } ?? false
        switch action {
        case #selector(kiteBack): return tab?.canGoBack ?? false
        case #selector(kiteForward): return tab?.canGoForward ?? false
        case #selector(kiteStop): return tab?.isLoading ?? false
        case #selector(kiteReload), #selector(kiteAddBookmark), #selector(kiteAddToReadingList), #selector(kiteFind):
            return hasPage
        case #selector(kitePrint): return hasPage && tab?.webView != nil
        case #selector(kiteCloseOtherTabs): return store.visibleTabs.count > 1
        case #selector(kiteReader): return tab.map { hasPage && Panels.readerAvailable($0) } ?? false
        case #selector(kiteZoomIn), #selector(kiteZoomOut), #selector(kiteActualSize): return tab?.webView != nil && hasPage
        case #selector(kiteToggleSidebar): return padChrome != nil
        case #selector(kiteNextTab), #selector(kitePreviousTab): return store.visibleTabs.count > 1
        case #selector(kiteReopenClosedTab): return !RecentlyClosed.shared.entries(for: store).isEmpty
        case #selector(kiteMoveTabToNewWindow): return UIApplication.shared.supportsMultipleScenes && store.allTabs.count > 1
        case #selector(kiteNewWindow), #selector(kiteCloseWindow): return UIApplication.shared.supportsMultipleScenes
        case #selector(kiteSelectTab(_:)):
            guard let number = (sender as? UIKeyCommand)?.propertyList as? Int else { return true }
            return number == 9 ? !store.visibleTabs.isEmpty : number <= store.visibleTabs.count
        default: return super.canPerformAction(action, withSender: sender)
        }
    }
}
