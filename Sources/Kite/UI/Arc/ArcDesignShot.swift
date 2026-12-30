#if DEBUG
import AppKit

/// Debug-only scenes for comparing the Arc chrome with real Arc side by side
/// (docs/arc-ui-spec.md). Builds a scene in a 1280×800 window, prints its window
/// number and keeps it up so `screencapture -o -l <n>` can grab it, then quits:
///
///   Kite -KiteBackground YES -KiteDataDir $(mktemp -d) -restoreSession NO -interface arc \
///        -KiteArcDesignShot tabs [-KiteArcDesignHold 15] [-KiteAppearance dark]
///
/// Scenes: `empty` (two favorites, no tab), `tabs` (three Today tabs, the first
/// selected), `hidden` (sidebar hidden), `private` / `private-empty` (a private
/// window with / without tabs), `groups` (tab groups: open, collapsed, unnamed,
/// mixed with ungrouped tabs), `pages` (local pages: `-KiteArcDesignPage light|dark|plain`
/// picks the one in front: white, dark theme-color, dark without theme-color).
/// `-KiteArcDesignCommandBar YES` opens the command bar (⌘T),
/// `-KiteArcDesignAddress YES` the expanded address (⌘L, from the pill).
@MainActor
enum ArcDesignShot {
    private static var started = false

    static func runIfRequested(_ chrome: ArcChrome) {
        guard AppDelegate.isBackground, let scene = LaunchArguments.string("KiteArcDesignShot"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        if scene.hasPrefix("private") {
            // Build the scene in a private window instead of this one.
            DispatchQueue.main.async {
                (NSApp.delegate as? AppDelegate)?.newPrivateWindow(nil)
            }
            pendingPrivate = true
            return
        }
        // After the controller's own setup (it selects a tab if none is).
        DispatchQueue.main.async { build(scene, chrome) }
    }

    private static var pendingPrivate = false

    /// Called for every Arc chrome install: picks up the private window.
    static func chromeInstalled(_ chrome: ArcChrome) {
        guard pendingPrivate, chrome.model.isPrivate, let scene = LaunchArguments.string("KiteArcDesignShot") else { return }
        pendingPrivate = false
        DispatchQueue.main.async { build(scene, chrome) }
    }

    /// Today: a tab, "Work" (blue, open, its 2nd tab selected), a tab, "Reading"
    /// (green, collapsed), an unnamed purple group.
    private static func buildGroups(_ model: BrowserModel) {
        let urls = ["https://www.apple.com/", "https://github.com/", "https://developer.apple.com/documentation/appkit",
                    "https://www.figma.com/", "https://news.ycombinator.com/", "https://en.wikipedia.org/wiki/Kite",
                    "https://www.nytimes.com/", "https://www.youtube.com/", "https://www.reddit.com/"]
        let tabs = urls.map { model.newTab(url: URL(string: $0), select: false) }
        model.currentSpace.tabs = tabs
        model.structureDidChange()
        model.createGroup(with: Array(tabs[1...3]), title: "Work", color: .blue)
        let reading = model.createGroup(with: Array(tabs[5...6]), title: "Reading", color: .green)
        model.createGroup(with: Array(tabs[7...8]), color: .purple)
        model.select(tabs[2])
        model.setCollapsed(reading, true)
    }

    /// A local test page: `background`, optionally a `<meta name="theme-color">`.
    static func page(_ title: String, background: String, theme: String? = nil, ink: String = "#888") -> URL {
        let meta = theme.map { "<meta name=\"theme-color\" content=\"\($0)\">" } ?? ""
        let html = "<!doctype html><html><head><title>\(title)</title>\(meta)</head>"
            + "<body style=\"margin:0;background:\(background);color:\(ink);font:15px system-ui;height:3000px\">"
            + "<h1 style=\"margin:0;padding:24px 32px\">\(title)</h1>"
            + "<p style=\"padding:0 32px;max-width:640px;line-height:1.6\">The sidebar is white behind a light page "
            + "and black behind a dark one.</p></body></html>"
        return URL(string: "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
    }

    private static func buildPages(_ model: BrowserModel) {
        let pages = [
            ("light", page("White Page", background: "#ffffff", ink: "#333")),
            ("dark", page("Dark News", background: "#101820", theme: "#101820", ink: "#d8dde3")),
            ("plain", page("No Theme Color", background: "#1d1d1f", ink: "#ccc")),
        ]
        let pick = LaunchArguments.string("KiteArcDesignPage") ?? "light"
        var front: Tab?
        for (name, url) in pages {
            let tab = model.newTab(url: url, select: false)
            if name == pick { front = tab }
        }
        if let front { model.select(front) }
    }

    private static func build(_ scene: String, _ chrome: ArcChrome) {
        let model = chrome.model
        guard let window = chrome.controller.window else { return }
        window.setContentSize(NSSize(width: 1280, height: 800))
        chrome.setSidebarHidden(false, animated: false)
        let space = model.currentSpace
        if !model.isPrivate {
            space.name = "Space 1"
            space.icon = "globe.americas.fill"
            model.updateSpace(space)
        }
        for tab in space.tabs { model.close(tab) }
        if scene == "empty" || scene == "nofav" {
            // No selected tab: select a throwaway Today tab and close it first.
            model.close(model.newTab(url: nil, select: true))
        }
        if !model.isPrivate, scene != "nofav" {
            for url in ["https://example.com/", "https://www.wikipedia.org/"] {
                let tab = model.newTab(url: URL(string: url), select: false)
                model.move(tab, to: .favorites, index: .max)
            }
        }
        if scene == "groups" {
            buildGroups(model)
        } else if scene == "pages" {
            buildPages(model)
        } else if !["empty", "nofav", "private-empty"].contains(scene) {
            for url in ["https://example.com/", "https://en.wikipedia.org/wiki/Kite", "https://www.apple.com/macos/"] {
                model.newTab(url: URL(string: url), select: true)
            }
        }
        if scene == "hidden" { chrome.setSidebarHidden(true, animated: false) }
        chrome.dismissCommandBar(restoreFocus: false)
        let hold = Double(LaunchArguments.string("KiteArcDesignHold") ?? "") ?? 15
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            chrome.dismissCommandBar(restoreFocus: false)
            if LaunchArguments.bool("KiteArcDesignCommandBar") { chrome.showCommandBar(.newTab) }
            if LaunchArguments.bool("KiteArcDesignAddress") { chrome.showCommandBar(.currentTab) }
            print("ARC DESIGN selected: \(model.selectedTab?.url?.absoluteString ?? "none")")
            // `-KiteArcDesignSettings <section>`: capture the settings page instead.
            if let section = LaunchArguments.string("KiteArcDesignSettings") {
                Settings.open(section: section, from: chrome.controller)
                print("ARC DESIGN WINDOW \(window.windowNumber)")   // settings open as a tab
            } else {
                print("ARC DESIGN WINDOW \(window.windowNumber)")
            }
            fflush(stdout)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { exit(0) }
        }
    }
}
#endif
