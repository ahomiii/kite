#if DEBUG
import AppKit

/// Debug-only: `-KiteDemoTabs <host:port>` fills the first window with the tabs
/// and groups of the Brave reference screenshots (docs/presets.md), for
/// side-by-side visual checks: Kite Docs, Work [Inbox, Calendar] (Inbox
/// selected), an unnamed green group [Design review], Later [Notes, Recipes]
/// collapsed, Weather.
@MainActor
enum BraveDemo {
    private static var done = false

    static func runIfRequested(_ model: BrowserModel) {
        guard AppDelegate.isBackground, !done, let base = UserDefaults.standard.string(forKey: "KiteDemoTabs"),
              let root = URL(string: "http://" + base) else { return }
        done = true
        // After the window's first New Tab Page opened (AppDelegate.newWindow).
        DispatchQueue.main.async { fill(model, root: root) }
    }

    private static func fill(_ model: BrowserModel, root: URL) {
        // `-KiteDemoPrivate YES`: a private window with Inbox and Calendar instead.
        if UserDefaults.standard.bool(forKey: "KiteDemoPrivate"), let app = NSApp.delegate as? AppDelegate {
            let original = app.windows.first { $0.model === model }
            app.newPrivateWindow(nil)   // the real ⇧⌘N path
            guard let privateModel = app.windows.last?.model, privateModel.isPrivate else { return }
            let empty = privateModel.stripTabs
            for title in ["Inbox", "Calendar"] {
                let tab = Tab(url: root.appendingPathComponent(title.lowercased() + ".html"), title: title, isPrivate: true)
                privateModel.insert(tab, select: privateModel.stripTabs.count == empty.count)
            }
            for tab in empty { privateModel.close(tab) }
            original?.window?.close()
            return
        }
        let keepNTP = UserDefaults.standard.bool(forKey: "KiteDemoNTP")
        let empty = model.stripTabs
        var tabs: [Tab] = []
        for title in ["Kite Docs", "Inbox", "Calendar", "Design review", "Notes", "Recipes", "Weather"] {
            let page = title.lowercased().replacingOccurrences(of: " ", with: "-") + ".html"
            let tab = Tab(url: root.appendingPathComponent(page), title: title, isPrivate: model.isPrivate)
            model.insert(tab, select: false)
            tabs.append(tab)
        }
        if !keepNTP { for tab in empty { model.close(tab) } }
        model.createGroup(with: [tabs[1], tabs[2]], title: "Work", color: .blue)
        model.createGroup(with: [tabs[3]], color: .green)
        let later = model.createGroup(with: [tabs[4], tabs[5]], title: "Later", color: .purple)
        model.setCollapsed(later, true)
        if !keepNTP { model.select(tabs[1]) }
        // `-KiteDemoMoveTab YES`: "Move tab to new window" on Weather (windows built with tabs).
        if UserDefaults.standard.bool(forKey: "KiteDemoMoveTab"), let app = NSApp.delegate as? AppDelegate,
           let original = app.windows.first(where: { $0.model === model }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                TabGroupActions.moveTabToNewWindow(tabs[6], from: original)
                original.window?.close()
            }
        }
    }
}
#endif
