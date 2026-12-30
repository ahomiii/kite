import AppKit
import WebKit

/// Menu-bar items for the features, added to MainMenu's menus by title, plus
/// the Brave app-menu additions. Every item works in every preset; ⌘S is
/// "Save Page As…" in the tab-strip presets and "Toggle Sidebar" in Arc
/// (`Shortcuts` moves it when the interface changes).
@MainActor
enum FeatureMenus {
    static func install(into main: NSMenu) {
        let commands = FeatureCommands.shared
        func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
            item.target = commands
            return item
        }
        func menu(_ title: String) -> NSMenu? { main.items.first { $0.submenu?.title == title }?.submenu }

        // File
        if let file = menu("File") {
            let save = MainMenu.keyed("savePage", item("Save Page As…", #selector(FeatureCommands.savePageAs(_:))))
            let index = file.items.firstIndex { $0.action == #selector(BrowserWindowController.printPage(_:)) } ?? file.items.count
            file.insertItem(save, at: index)
            file.insertItem(MainMenu.keyed("exportPDF", item("Export as PDF…", #selector(FeatureCommands.exportPDF(_:)))), at: index + 1)
            file.insertItem(MainMenu.keyed("addToReadingList", item("Add Page to Reading List", #selector(FeatureCommands.addToReadingList(_:)))),
                            at: index + 2)
            file.insertItem(.separator(), at: index + 3)
            file.addItem(.separator())
            // File ▸ Import From ▸ All Browsers… / each browser… / files (Onboarding/ImportPrompt.swift).
            file.addItem(ImportPrompt.fileMenuItem(allBrowsers: item("Import Browser Data…", #selector(FeatureCommands.importData(_:)))))
        }

        // View
        if let view = menu("View") {
            let sidebar = view.items.first { $0.action == #selector(BrowserWindowController.toggleSidebar(_:)) }
            let anchor = (view.items.firstIndex { $0 === sidebar } ?? 0) + 1
            view.insertItem(MainMenu.keyed("sidePanel", item("Show Side Panel", #selector(FeatureCommands.toggleBraveSidebar(_:)))), at: anchor)
            view.insertItem(MainMenu.keyed("readingList", item("Show Reading List", #selector(FeatureCommands.showReadingList(_:)))),
                            at: anchor + 1)

            let developer = NSMenu(title: "Developer")
            developer.items = [
                MainMenu.keyed("viewSource", item("View Source", #selector(FeatureCommands.viewSource(_:)))),
                MainMenu.keyed("devTools", item("Developer Tools", #selector(FeatureCommands.toggleDeveloperTools(_:)))),
                MainMenu.keyed("inspectElement", item("Inspect Elements", #selector(FeatureCommands.inspectElements(_:)))),
                MainMenu.keyed("jsConsole", item("JavaScript Console", #selector(FeatureCommands.javaScriptConsole(_:)))),
            ]
            let developerItem = NSMenuItem(title: "Developer", action: nil, keyEquivalent: "")
            developerItem.submenu = developer
            let fullScreen = view.items.lastIndex { $0.action == #selector(NSWindow.toggleFullScreen(_:)) } ?? view.items.count
            view.insertItem(MainMenu.keyed("readerMode", item("Reader Mode", #selector(FeatureCommands.toggleReaderMode(_:)))), at: fullScreen)
            view.insertItem(MainMenu.keyed("pictureInPicture", item("Picture in Picture", #selector(FeatureCommands.pictureInPicture(_:)))), at: fullScreen + 1)
            view.insertItem(.separator(), at: fullScreen + 2)
            view.insertItem(developerItem, at: fullScreen + 3)
            view.insertItem(.separator(), at: fullScreen + 4)
        }

        // History
        if let history = menu("History") {
            history.addItem(MainMenu.keyed("clearBrowsingData", item("Clear Browsing Data…", #selector(FeatureCommands.clearBrowsingData(_:)))))
        }

        // Profiles (Brave/Chrome have a top-level Profiles menu on macOS)
        let profiles = LazyMenu(title: "Profiles") { menu in Profiles.fillMenu(menu) }
        let profilesItem = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profilesItem.submenu = profiles
        let tabIndex = main.items.firstIndex { $0.submenu?.title == "Tab" } ?? main.items.count
        main.insertItem(profilesItem, at: tabIndex)

        // Window
        if let window = menu("Window") {
            let index = window.items.firstIndex { $0.action == #selector(NSApplication.arrangeInFront(_:)) } ?? window.items.count
            window.insertItem(MainMenu.keyed("taskManager", item("Task Manager", #selector(FeatureCommands.showTaskManager(_:)))), at: max(0, index - 1))
        }

    }

    /// Brave's app menu: Save and share ▸ Save page as / Export as PDF, More
    /// tools ▸ Reader mode, Task manager, View page source; Reading list ▸ and
    /// Profiles ▸ after Bookmarks.
    static func extendAppMenu(_ menu: NSMenu, controller: BrowserWindowController) {
        let tab = controller.targetTab
        let webView = tab?.webView
        func submenu(_ title: String) -> NSMenu? { menu.items.first { $0.submenu?.title == title }?.submenu }

        if let share = submenu("Save and share") {
            let save = ClosureMenuItem("Save page as…", key: "s", symbol: "square.and.arrow.down") { [weak webView] in
                if let webView { SavePage.saveAs(webView) }
            }
            save.isEnabled = webView?.url != nil
            share.insertItem(save, at: 0)
            let pdf = ClosureMenuItem("Export as PDF…", symbol: "doc.richtext") { [weak webView] in
                if let webView { SavePage.exportPDF(webView) }
            }
            pdf.isEnabled = webView?.url != nil
            share.insertItem(pdf, at: 1)
            share.insertItem(.separator(), at: 2)
        }

        if let tools = submenu("More tools") {
            let reader = ClosureMenuItem(ReaderMode.isActive(tab) ? "Exit reader mode" : "Reader mode", key: "r",
                                         modifiers: [.command, .option], symbol: "doc.plaintext") { [weak tab] in
                if let tab { ReaderMode.toggle(tab) }
            }
            reader.isEnabled = ReaderMode.isAvailable(tab)
            tools.insertItem(reader, at: 0)
            tools.insertItem(.separator(), at: 1)
            if tools.items.last?.isSeparatorItem == false { tools.addItem(.separator()) }
            tools.addItem(ClosureMenuItem("Task manager", key: "\u{1b}", modifiers: [.shift], symbol: "list.bullet.rectangle") {
                TaskManager.shared.show()
            })
            let source = ClosureMenuItem("View page source", key: "u", modifiers: [.command, .option], symbol: "curlybraces") { [weak webView] in
                if let webView { DevTools.viewSource(of: webView) }
            }
            source.isEnabled = webView?.url.map { $0.scheme == "http" || $0.scheme == "https" } ?? false
            tools.addItem(source)
        }

        let bookmarks = menu.items.firstIndex { $0.submenu?.title == "Bookmarks and lists" }
        let reading = LazyMenu(title: "Reading list") { [weak controller] list in
            guard let controller else { return }
            let tab = controller.targetTab
            let add = ClosureMenuItem("Add tab to reading list", key: "d", modifiers: [.command, .option, .shift]) { [weak controller] in
                if let controller { BraveSidebar.addCurrentPage(controller: controller) }
            }
            add.isEnabled = tab?.url.map { $0.scheme == "http" || $0.scheme == "https" } ?? false
            list.addItem(add)
            list.addItem(ClosureMenuItem("Show reading list") { [weak controller] in
                if let controller { BraveSidebar.show(.readingList, controller: controller) }
            })
            let unread = ReadingList.shared.unread.prefix(10)
            if !unread.isEmpty { list.addItem(.separator()) }
            for item in unread {
                let entry = ClosureMenuItem(item.title) { [weak controller] in
                    ReadingList.shared.setRead(item.id, true)
                    controller?.open(item.url, newTab: true)
                }
                entry.image = AppMenu.menuFavicon(item.url)
                list.addItem(entry)
            }
        }
        let readingItem = AppMenu.submenuItem("Reading list", symbol: "eyeglasses", reading)
        let profiles = AppMenu.submenuItem("Profiles", symbol: "person.crop.circle",
                                           LazyMenu(title: "Profiles") { Profiles.fillMenu($0) })
        let index = bookmarks.map { $0 + 1 } ?? menu.items.count
        menu.insertItem(readingItem, at: index)
        if let newPrivate = menu.items.firstIndex(where: { $0.title == "New Private Window" }) {
            menu.insertItem(profiles, at: newPrivate + 1)
        }
    }
}

/// Target of the feature menu items; acts on the front browser window.
@MainActor
final class FeatureCommands: NSObject, NSMenuItemValidation {
    static let shared = FeatureCommands()

    private var controller: BrowserWindowController? { Features.frontController }
    /// The page commands act on (the Arc Peek when one is open, else the selected tab).
    private var tab: Tab? { controller?.targetTab }
    private var webView: WKWebView? { tab?.webView }
    private var hasWebPage: Bool {
        guard let url = webView?.url else { return false }
        return url.scheme == "http" || url.scheme == "https" || url.scheme == "file"
    }

    @objc func savePageAs(_ sender: Any?) { if let webView { SavePage.saveAs(webView) } }
    @objc func exportPDF(_ sender: Any?) { if let webView { SavePage.exportPDF(webView) } }
    @objc func addToReadingList(_ sender: Any?) { if let controller { BraveSidebar.addCurrentPage(controller: controller) } }
    @objc func importData(_ sender: Any?) { ImportAssistant.show() }
    @objc func toggleBraveSidebar(_ sender: Any?) { if let controller { BraveSidebar.toggle(controller: controller) } }
    @objc func showReadingList(_ sender: Any?) { if let controller { BraveSidebar.show(.readingList, controller: controller) } }
    @objc func viewSource(_ sender: Any?) { if let webView { DevTools.viewSource(of: webView) } }
    @objc func toggleDeveloperTools(_ sender: Any?) { if let webView { DevTools.toggleInspector(webView) } }
    @objc func inspectElements(_ sender: Any?) { if let webView { DevTools.inspectElement(webView) } }
    @objc func javaScriptConsole(_ sender: Any?) { if let webView { DevTools.showConsole(webView) } }
    @objc func toggleReaderMode(_ sender: Any?) { if let tab { ReaderMode.toggle(tab) } }
    @objc func pictureInPicture(_ sender: Any?) { if let webView { PictureInPicture.toggle(in: webView) } }
    @objc func clearBrowsingData(_ sender: Any?) { controller?.openSettings(section: "clearBrowserData") }
    @objc func showTaskManager(_ sender: Any?) { TaskManager.shared.show() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(savePageAs(_:)), #selector(exportPDF(_:)), #selector(pictureInPicture(_:)):
            return hasWebPage
        case #selector(addToReadingList(_:)):
            return webView?.url.map { $0.scheme == "http" || $0.scheme == "https" } ?? false
        case #selector(viewSource(_:)):
            return hasWebPage
        case #selector(toggleDeveloperTools(_:)), #selector(inspectElements(_:)), #selector(javaScriptConsole(_:)):
            return webView != nil && DevTools.isSupported
        case #selector(toggleReaderMode(_:)):
            let tab = self.tab
            item.title = ReaderMode.isActive(tab) ? "Exit Reader Mode" : "Reader Mode"
            return ReaderMode.isAvailable(tab)
        case #selector(toggleBraveSidebar(_:)):
            // The side panel: Arc only (inside the page card). Brave has no sidebar.
            item.isHidden = !BraveSidebar.isAvailable
            item.title = controller.map { BraveSidebar.isVisible(controller: $0) } == true ? "Hide Side Panel" : "Show Side Panel"
            return controller != nil && BraveSidebar.isAvailable
        case #selector(showReadingList(_:)):
            return controller != nil
        case #selector(importData(_:)):
            return true
        case #selector(clearBrowsingData(_:)):
            return controller != nil
        default:
            return true
        }
    }
}

extension BrowserWindowController {
    /// kite://settings#<section> in this window's settings tab (reused), every preset
    /// (App/Settings.swift); from a private window in a normal one.
    func openSettings(section: String? = nil) { Settings.open(section: section, from: self) }
}
