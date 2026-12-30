import UIKit
import WebKit

/// Clear History and Website Data: the Mac's "Delete browsing data" (a time range and what to
/// clear) in Safari's sheet, with Safari's Close All Tabs. Site settings and what Kite learned
/// carry no dates, so they are cleared whatever the range (the footer says so).
@MainActor
final class ClearHistoryViewController: UITableViewController {
    /// The Mac's time ranges.
    enum Timeframe: Int, CaseIterable {
        case lastHour, lastDay, lastWeek, lastFourWeeks, all
        var title: String { ["Last Hour", "Last 24 Hours", "Last 7 Days", "Last 4 Weeks", "All Time"][rawValue] }

        func start(now: Date = Date()) -> Date {
            switch self {
            case .lastHour: now.addingTimeInterval(-3600)
            case .lastDay: now.addingTimeInterval(-24 * 3600)
            case .lastWeek: now.addingTimeInterval(-7 * 24 * 3600)
            case .lastFourWeeks: now.addingTimeInterval(-28 * 24 * 3600)
            case .all: .distantPast
            }
        }
    }

    private enum Section: Int, CaseIterable { case range, kinds, tabs, button }

    private var timeframe = Timeframe.all
    /// The Mac's defaults: history, cookies and cache on; the downloads list and site settings off.
    private var kinds: Set<BrowsingDataCleaner.Kind> = [.history, .cookies, .cache, .learned]
    private var closeTabs = false
    private weak var browser: BrowserViewController?
    private var completion: (() -> Void)?

    static func present(from presenter: UIViewController, browser: BrowserViewController?, completion: (() -> Void)? = nil) {
        let controller = ClearHistoryViewController(style: .insetGrouped)
        controller.browser = browser
        controller.completion = completion
        let navigation = UINavigationController(rootViewController: controller)
        navigation.view.tintColor = Design.accent
        // A form sheet in a regular-width window, a sheet in a compact one (UIKit adapts it when
        // the window changes, e.g. an iPhone Duo folding).
        navigation.modalPresentationStyle = .formSheet
        navigation.preferredContentSize = CGSize(width: 460, height: 760)
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Clear History"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.accessibilityIdentifier = "clearHistoryTable"
        tableView.cellLayoutMarginsFollowReadableWidth = true
    }

    /// What Kite learned comes from history: clearing history always forgets it too.
    private var effectiveKinds: Set<BrowsingDataCleaner.Kind> {
        kinds.contains(.history) ? kinds.union([.learned]) : kinds
    }

    private var canClear: Bool { !effectiveKinds.isEmpty || closeTabs }

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .range: Timeframe.allCases.count
        case .kinds: BrowsingDataCleaner.Kind.allCases.count
        case .tabs, .button: 1
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .range: "Time Range"
        case .kinds: "Clear"
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        Section(rawValue: section) == .kinds ? "Site settings and what Kite learned are cleared whatever the time range." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.cell()
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default
        cell.accessibilityIdentifier = nil
        cell.isUserInteractionEnabled = true
        switch Section(rawValue: indexPath.section)! {
        case .range:
            let item = Timeframe(rawValue: indexPath.row)!
            content.text = item.title
            cell.accessoryType = item == timeframe ? .checkmark : .none
            cell.accessibilityTraits = item == timeframe ? [.button, .selected] : .button
        case .kinds:
            let kind = BrowsingDataCleaner.Kind.allCases[indexPath.row]
            let on = effectiveKinds.contains(kind)
            // Forced on while history is cleared.
            let locked = kind == .learned && kinds.contains(.history)
            content.text = kind.title
            if locked { content.textProperties.color = Design.textTertiary }
            cell.accessoryType = on ? .checkmark : .none
            cell.tintColor = locked ? Design.textTertiary : nil
            cell.selectionStyle = locked ? .none : .default
            cell.isUserInteractionEnabled = !locked
            cell.accessibilityIdentifier = "clear." + kind.rawValue
            cell.accessibilityTraits = locked ? [.button, .selected, .notEnabled] : on ? [.button, .selected] : .button
        case .tabs:
            content.text = "Close All Tabs"
            let toggle = UISwitch()
            toggle.isOn = closeTabs
            toggle.onTintColor = Design.accent
            toggle.accessibilityLabel = "Close All Tabs"
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                self?.closeTabs = toggle?.isOn ?? false
                self?.updateButton()
            }, for: .valueChanged)
            cell.accessoryView = toggle
            cell.selectionStyle = .none
            cell.accessibilityTraits = .none
        case .button:
            content.text = "Clear History"
            content.textProperties.color = canClear ? .systemRed : Design.textTertiary
            content.textProperties.font = Design.font(.body, weight: .semibold)
            content.textProperties.alignment = .center
            cell.accessibilityIdentifier = "confirmClearHistory"
            cell.accessibilityTraits = canClear ? .button : [.button, .notEnabled]
            cell.selectionStyle = canClear ? .default : .none
        }
        cell.contentConfiguration = content
        return cell
    }

    private func updateButton() {
        UIView.performWithoutAnimation {
            tableView.reloadSections([Section.button.rawValue], with: .none)
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Section(rawValue: indexPath.section)! {
        case .range:
            timeframe = Timeframe(rawValue: indexPath.row)!
            UIView.performWithoutAnimation { tableView.reloadSections([Section.range.rawValue], with: .none) }
        case .kinds:
            let kind = BrowsingDataCleaner.Kind.allCases[indexPath.row]
            if kinds.contains(kind) { kinds.remove(kind) } else { kinds.insert(kind) }
            UIView.performWithoutAnimation { tableView.reloadSections([Section.kinds.rawValue, Section.button.rawValue], with: .none) }
        case .button:
            guard canClear else { return }
            let completion = completion
            BrowsingDataCleaner.clear(effectiveKinds, since: timeframe.start(), closeTabs: closeTabs) { completion?() }
            dismiss(animated: true)
        case .tabs: break
        }
    }
}

/// Clears what the browser recorded since a date (the Mac's `browsingData.clear`).
@MainActor
enum BrowsingDataCleaner {
    enum Kind: String, CaseIterable {
        case history, cookies, cache, downloads, siteSettings, learned

        var title: String {
            switch self {
            case .history: "Browsing History"
            case .cookies: "Cookies and Site Data"
            case .cache: "Cached Images and Files"
            case .downloads: "Download List"
            case .siteSettings: "Site Settings"
            case .learned: "What Kite Learned"
            }
        }
    }

    /// Every kind of website data but Screen Time's: a request that includes it never returns on
    /// iOS 27.1 (and holds up the data store's later requests), so Clear History would never finish.
    static var clearedTypes: Set<String> {
        WKWebsiteDataStore.allWebsiteDataTypes().subtracting(["WKWebsiteDataTypeScreenTime"])
    }

    /// The Mac's split: caches are the cache kinds, everything else a site stores is its data
    /// (cookies, storage, service workers, media keys …).
    static let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                                          WKWebsiteDataTypeOfflineWebApplicationCache]

    static func websiteDataTypes(for kinds: Set<Kind>) -> Set<String> {
        var types = Set<String>()
        if kinds.contains(.cookies) { types.formUnion(clearedTypes.subtracting(cacheTypes)) }
        if kinds.contains(.cache) { types.formUnion(clearedTypes.intersection(cacheTypes)) }
        return types
    }

    static func clear(_ kinds: Set<Kind>, since date: Date, closeTabs: Bool, completion: (() -> Void)? = nil) {
        if closeTabs {
            // Every tab: pinned ones and every tab group's too.
            for store in TabLifecycle.shared.allStores { store.closeEverything() }
        }
        let all = date <= Date.distantPast.addingTimeInterval(1)
        let group = DispatchGroup()
        if kinds.contains(.history) {
            RecentlyClosed.shared.forgetAll()
            group.enter()
            if all {
                HistoryStore.shared.clear { group.leave() }
                FaviconStore.shared.clear()
                PrivacyReportStore.shared.clear()
            } else {
                HistoryStore.shared.delete(since: date) { group.leave() }
            }
        }
        // What preloading learned comes from history (docs/predictive-preload.md, rule 10).
        if kinds.contains(.learned) || kinds.contains(.history) { PredictFeature.forget() }
        if kinds.contains(.downloads) { Downloads.shared.clearInactive(since: date) }
        if kinds.contains(.siteSettings) { SitePermissions.resetAll() }
        let types = websiteDataTypes(for: kinds)
        if !types.isEmpty {
            if kinds.contains(.cookies) { LoginSync.willClearLocally() }   // stays on this device
            group.enter()
            WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: all ? .distantPast : date) { group.leave() }
        }
        // Pages on screen keep what they show in memory; the back/forward caches go.
        if kinds.contains(.history) || !types.isEmpty {
            for store in TabLifecycle.shared.allStores {
                for tab in store.allTabs { if let webView = tab.webView { WebKitPrivate.clearBackForwardCache(webView) } }
            }
        }
        group.notify(queue: .main) {
            BrowserData.changed()
            NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
            completion?()
        }
    }
}
