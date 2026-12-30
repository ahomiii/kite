import UIKit

// Extension points between the parts of the app. Each part fills in its closures /
// registers its items at launch (from a `static func install()` called in
// `Features.installAll()`), so the parts never edit each other's files.

// MARK: Data the UI shows

struct Suggestion: Hashable {
    enum Kind: Hashable { case topHit, search, history, bookmark, openTab, readingList }
    var kind: Kind
    var title: String
    /// The page to open (nil for a search).
    var url: URL?
    /// The query to search (kind == .search).
    var query: String?
    /// The tab to switch to (kind == .openTab).
    var tabID: UUID?
    /// History hits and the Top Hit: visits and the last one (the typing predictor's features).
    var visits = 0
    var lastVisit: Date?
    /// The Top Hit: decayed picks of its page after the typed prefix (`SuggestionPicks`, 0: none).
    var picks: Float = 0
}

struct SiteItem: Hashable {
    var title: String
    var url: URL
    var date: Date?
}

/// What the browser knows (history, bookmarks, reading list, suggestions, icons).
/// Defaults are empty; the data layer replaces them.
@MainActor
enum DataSources {
    /// Posted (main thread) when favorites, frequently visited, reading list or bookmarks
    /// change: the start page and other lists re-read the closures below.
    static let didChange = Notification.Name("KiteDataSourcesDidChange")
    /// Suggestions for what is typed in the address field. Called for every keystroke; the
    /// completion may run several times (local results first, then the search engine's).
    static var suggestions: (_ text: String, _ store: TabStore, _ completion: @escaping ([Suggestion]) -> Void) -> Void = { text, _, completion in
        completion(text.isEmpty ? [] : [Suggestion(kind: .search, title: text, query: text)])
    }
    /// Start page: Favorites (bookmarks bar folder), Frequently Visited, Reading List.
    static var favorites: () -> [SiteItem] = { [] }
    static var frequentlyVisited: () -> [SiteItem] = { [] }
    static var readingList: () -> [SiteItem] = { [] }
    static var isBookmarked: (URL) -> Bool = { _ in false }
    static var addBookmark: (_ title: String, _ url: URL, _ favorite: Bool) -> Void = { _, _, _ in }
    static var addToReadingList: (_ title: String, _ url: URL) -> Void = { _, _ in }
    /// The site's icon (cached on disk; `completion` may be called later). nil: a letter tile.
    static var favicon: (_ url: URL, _ completion: @escaping (UIImage?) -> Void) -> Void = { _, completion in completion(nil) }
    /// Privacy report figures for the start page (ad blocker).
    static var privacyReport: () -> PrivacyReport = { PrivacyReport() }
}

struct PrivacyReport {
    var blockedTotal = 0
    var blockedLast7Days = 0
    var sitesProtected = 0
    var topBlocked: [(name: String, count: Int)] = []
}

// MARK: Screens the chromes open

@MainActor
enum Panels {
    /// Bookmarks / Reading List / History (Safari's book button).
    static var showLibrary: (BrowserViewController) -> Void = { _ in }
    static var showSettings: (BrowserViewController) -> Void = { _ in }
    static var showDownloads: (BrowserViewController) -> Void = { _ in }
    /// All tabs as a grid (both chromes).
    static var showTabOverview: (BrowserViewController) -> Void = { _ in }
    static var share: (_ tab: Tab, _ browser: BrowserViewController, _ sourceView: UIView?) -> Void = { _, _, _ in }
    static var findInPage: (BrowserViewController) -> Void = { _ in }
    static var reader: (BrowserViewController) -> Void = { _ in }
    /// Whether Reader is available for the tab (the address field shows its button).
    static var readerAvailable: (Tab) -> Bool = { _ in false }
}

// MARK: Page menu

/// The page menu (Safari's "…" / page-format menu): each feature registers a section;
/// chromes build the `UIMenu` with `PageMenu.menu(for:in:)`.
@MainActor
enum PageMenu {
    typealias Section = (_ tab: Tab, _ browser: BrowserViewController) -> [UIMenuElement]
    private static var sections: [(order: Int, section: Section)] = []

    /// Lower `order` comes first: 0–99 page tools (zoom, reader, find, source), 100–199 the
    /// site (desktop site, Website Settings, ad blocker, privacy report), 200–299 saving
    /// (bookmark, favorites, reading list), 300+ app (downloads). Sharing, printing and saving
    /// files are in the share sheet, as in Safari.
    static func register(order: Int, _ section: @escaping Section) {
        sections.append((order, section))
        sections.sort { $0.order < $1.order }
    }

    /// One inline group per hundred (page tools, site, save, app): sections in the same range
    /// share a group, so the menu has one separator between kinds of things, not one per feature.
    static func menu(for tab: Tab, in browser: BrowserViewController) -> UIMenu {
        var groups: [(range: Int, elements: [UIMenuElement])] = []
        for (order, section) in sections {
            let elements = section(tab, browser)
            guard !elements.isEmpty else { continue }
            if let last = groups.last, last.range == order / 100 {
                groups[groups.count - 1].elements += elements
            } else {
                groups.append((order / 100, elements))
            }
        }
        return UIMenu(children: groups.map { UIMenu(options: .displayInline, children: $0.elements) })
    }
}

// MARK: Settings

/// Settings are built from sections features register (UITableView, grouped).
@MainActor
enum SettingsRegistry {
    struct Section {
        var title: String?
        var footer: String?
        var rows: [Row]
        /// Words Settings' search also finds the section by (what its sub-pages hold).
        var keywords: [String] = []
        /// The rows go at the end of the section registered before this one, in the same group
        /// (a feature adding its row to Tabs or Privacy); the title is then ignored.
        var joinsPrevious = false
    }

    /// Post (main thread) when something a section shows changed outside `Preferences`
    /// (a status, a count): an open Settings reads its sections again.
    nonisolated static let didChange = Notification.Name("KiteSettingsDidChange")

    enum Row {
        case toggle(title: String, symbol: String?, get: () -> Bool, set: (Bool) -> Void)
        /// Up to 4 options: a pop-up menu in the row; more: a pushed list with a checkmark.
        case choice(title: String, symbol: String?, options: [String], get: () -> Int, set: (Int) -> Void)
        case action(title: String, symbol: String?, destructive: Bool, run: (UIViewController) -> Void)
        case link(title: String, symbol: String?, detail: () -> String?, open: () -> UIViewController)
        /// Long details wrap under the title.
        case info(title: String, detail: () -> String)
        /// One of a few choices spelled out in the list (Settings ▸ Performance): a checkmark
        /// row with its explanation under the title.
        case option(title: String, subtitle: String?, selected: () -> Bool, select: () -> Void)
        /// A sub-page of Settings (the same list over `sections`). Search finds its rows too.
        /// `kiteHeader`: the Kite mark, name and version above it (About).
        case page(title: String, symbol: String?, detail: () -> String?, kiteHeader: Bool = false, sections: () -> [Section])
        /// The row dimmed and not interactive (a switch that can't be used in this state).
        indirect case disabled(Row)

        var title: String {
            switch self {
            case .toggle(let title, _, _, _), .choice(let title, _, _, _, _), .action(let title, _, _, _),
                 .link(let title, _, _, _), .info(let title, _), .option(let title, _, _, _), .page(let title, _, _, _, _): title
            case .disabled(let row): row.title
            }
        }
    }

    /// Where each part of Settings goes, in Safari's order. A feature adds rows to a group
    /// by registering a section with `joinsPrevious` right after it.
    enum Order {
        static let general = 0              // Default Browser App, Appearance
        static let search = 10
        static let autofill = 100           // Passwords, Addresses, Payment Cards
        static let sync = 150               // iCloud Sync
        static let tabs = 200               // address bar, Close Tabs, Sleep Inactive Tabs, restore
        static let startPage = 250
        static let privacy = 300            // the blocking switches, GPC
        static let privacyPages = 340       // Privacy Report, exceptions, filter lists, Cookies and Site Data
        static let clearHistory = 390
        static let websites = 400           // Settings for Websites
        static let performance = 500
        static let importExport = 600
        static let advanced = 800
        static let about = 900
    }

    /// Ordered by `Order`. A section's rows are read again whenever Settings refreshes (a
    /// preference changed, the page appears), so `make` may return different rows by state.
    private(set) static var sections: [(order: Int, make: () -> Section)] = []

    static func register(order: Int, _ make: @escaping () -> Section) {
        sections.append((order, make))
        sections.sort { $0.order < $1.order }
    }
}

// MARK: Installation

@MainActor
enum Features {
    private static var installed = false

    /// Every part's `install()` (FeatureList.swift); called once at launch, before the
    /// first web view is configured.
    static func installAll() {
        guard !installed else { return }
        installed = true
        #if DEBUG || KITE_BENCH
        if Bench.enabled {
            // Bench builds: what each part's install() costs on the main thread before the first frame.
            for (index, install) in FeatureList.all.enumerated() {
                let start = CACurrentMediaTime()
                install()
                Bench.write(String(format: "info\tinstall.%d\t%.3f", index, (CACurrentMediaTime() - start) * 1000))
            }
            return
        }
        #endif
        for install in FeatureList.all { install() }
    }
}
