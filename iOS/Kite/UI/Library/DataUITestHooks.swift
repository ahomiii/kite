#if DEBUG
import UIKit

/// Debug builds only, for UI tests (KiteUITests/LibraryScreenshotTests):
///   -KiteUITestData YES      stores in a temporary folder, seeded with sample data
///                            (passwords in memory)
///   -KiteOpenPanel <name>    library | readingList | history | bookmarkFolder | settings |
///                            passwords | about | clearHistory | savePrompt | autofill
///   -KiteAppearance dark     forces dark (or light) mode
/// They never run in release builds.
@MainActor
enum DataUITestHooks {
    static func start() {
        let defaults = UserDefaults.standard
        guard BrowserData.isUITestRun else { return }
        seed()
        let panel = defaults.string(forKey: "KiteOpenPanel")
        let appearance = defaults.string(forKey: "KiteAppearance")
        guard panel != nil || appearance != nil else { return }
        waitForBrowser { browser in
            if let appearance {
                browser.view.window?.overrideUserInterfaceStyle = appearance == "dark" ? .dark : .light
            }
            if let panel { open(panel, in: browser) }
        }
    }

    private static func waitForBrowser(_ body: @escaping (BrowserViewController) -> Void, attempt: Int = 0) {
        if let browser = BrowserViewController.all.first, browser.view.window != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { body(browser) }
        } else if attempt < 50 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForBrowser(body, attempt: attempt + 1) }
        }
    }

    private static func open(_ panel: String, in browser: BrowserViewController) {
        switch panel {
        case "library": LibraryViewController.present(in: browser, mode: .bookmarks)
        case "readingList": LibraryViewController.present(in: browser, mode: .readingList)
        case "history": LibraryViewController.present(in: browser, mode: .history)
        case "bookmarkFolder":
            LibraryViewController.present(in: browser, mode: .bookmarks)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let navigation = browser.presentedViewController as? UINavigationController,
                      let work = BookmarkStore.shared.root.children?.first(where: { $0.title == "Work" }) else { return }
                let folder = LibraryViewController(mode: .bookmarks, folder: work)
                folder.browser = browser
                navigation.pushViewController(folder, animated: false)
            }
        case "settings": Panels.showSettings(browser)
        case "passwords", "about":
            Panels.showSettings(browser)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let navigation = browser.presentedViewController as? UINavigationController else { return }
                navigation.pushViewController(panel == "about" ? SettingsViewController(title: "About Kite", kiteHeader: true, sections: { AboutKite.sections(improve: .shared) }) : PasswordsViewController(), animated: false)
            }
        case "clearHistory":
            LibraryViewController.present(in: browser, mode: .history)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                guard let library = browser.presentedViewController else { return }
                ClearHistoryViewController.present(from: library, browser: browser)
            }
        case "savePrompt":
            let request = PasswordSaveRequest(origin: SiteOrigin(string: "https://accounts.example.com")!, username: "alex@example.com",
                                              password: "correct-horse", mode: .save, webView: nil)
            PasswordUI.showSavePrompt(request, in: browser)
        default: break
        }
    }

    /// A believable library: favorites, folders, history over a few days, reading list,
    /// saved logins.
    private static func seed() {
        let bookmarks = BookmarkStore.shared
        let favorites = bookmarks.favorites
        for (title, url) in [("Apple", "https://www.apple.com/"), ("Wikipedia", "https://en.wikipedia.org/"),
                             ("GitHub", "https://github.com/"), ("Hacker News", "https://news.ycombinator.com/")] {
            bookmarks.add(url: URL(string: url)!, title: title, to: favorites)
        }
        let work = bookmarks.addFolder(title: "Work")
        bookmarks.add(url: URL(string: "https://developer.apple.com/documentation/webkit")!, title: "WebKit | Apple Developer Documentation", to: work)
        bookmarks.add(url: URL(string: "https://webkit.org/blog/")!, title: "Blog | WebKit", to: work)
        bookmarks.add(url: URL(string: "https://www.figma.com/")!, title: "Figma", to: work)
        let recipes = bookmarks.addFolder(title: "Recipes")
        bookmarks.add(url: URL(string: "https://cooking.nytimes.com/")!, title: "NYT Cooking", to: recipes)
        bookmarks.add(url: URL(string: "https://www.bbc.com/news")!, title: "BBC News", to: bookmarks.root)
        bookmarks.add(url: URL(string: "https://www.theverge.com/")!, title: "The Verge", to: bookmarks.root)

        let reading = ReadingList.shared
        reading.add(url: URL(string: "https://www.theatlantic.com/technology/kites")!, title: "The Quiet Return of the Kite: Why Wind Toys Are Having a Moment")
        reading.add(url: URL(string: "https://webkit.org/blog/liquid-glass/")!, title: "Designing for Liquid Glass on the Web")
        reading.add(url: URL(string: "https://www.nationalgeographic.com/travel/article/kite-festivals")!, title: "The World’s Most Colorful Kite Festivals")
        if let first = reading.items.last { reading.setRead(first.id, true) }

        let history = HistoryStore.shared
        let now = Date()
        let visits: [(String, String, TimeInterval)] = [
            ("https://www.apple.com/", "Apple", 600),
            ("https://www.apple.com/iphone/", "iPhone - Apple", 900),
            ("https://en.wikipedia.org/wiki/Kite", "Kite - Wikipedia", 1800),
            ("https://github.com/WebKit/WebKit", "GitHub - WebKit/WebKit: Home of the WebKit project", 3600),
            ("https://news.ycombinator.com/", "Hacker News", 5400),
            ("https://developer.apple.com/documentation/webkit/wkwebview", "WKWebView | Apple Developer Documentation", 86400 + 3600),
            ("https://www.bbc.com/news", "Home - BBC News", 86400 + 7200),
            ("https://www.theverge.com/", "The Verge", 86400 + 9000),
            ("https://maps.apple.com/", "Apple Maps", 2 * 86400 + 4000),
            ("https://www.nytimes.com/", "The New York Times - Breaking News", 3 * 86400),
        ]
        for (url, title, ago) in visits {
            history.recordVisit(url: URL(string: url)!, title: title, date: now.addingTimeInterval(-ago))
        }
        history.recordVisit(url: URL(string: "https://www.apple.com/")!, title: "Apple", date: now.addingTimeInterval(-300))
        history.refreshTopSites()

        PasswordStore.shared.save([
            (Login(origin: SiteOrigin(string: "https://github.com")!, username: "alex"), "fixture-1"),
            (Login(origin: SiteOrigin(string: "https://accounts.example.com")!, username: "alex@example.com"), "fixture-2"),
            (Login(origin: SiteOrigin(string: "https://www.wikipedia.org")!, username: "AlexK"), "fixture-3"),
        ])
    }
}
#endif
