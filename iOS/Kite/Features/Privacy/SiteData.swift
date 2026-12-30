import UIKit
import WebKit

/// Cookies and site data (the Mac's Settings ▸ Privacy ▸ "Cookies and site data…"): the
/// sites that store data in the default data store (private tabs' store is never shown),
/// what kind, and removing one site's or all of it. Removing tells login sync first, the
/// way Clear History does, so the removal stays on this device.
@MainActor
enum SiteData {
    struct Site: Hashable {
        let name: String
        let kinds: [String]
    }

    static var store: WKWebsiteDataStore = .default()

    static func install() {
        // With the other privacy pages (ShieldsSettings).
        SettingsRegistry.register(order: SettingsRegistry.Order.privacyPages + 5) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .link(title: "Cookies and Site Data", symbol: "externaldrive", detail: { nil }, open: { SiteDataViewController() }),
            ], joinsPrevious: true)
        }
    }

    /// Every kind of website data except Screen Time's (not data a site stores; on the
    /// iOS 27.1 simulator asking for it never returns, measured).
    static let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting(["WKWebsiteDataTypeScreenTime"])

    static func sites() async -> [Site] {
        let records = await store.dataRecords(ofTypes: types)
        return records.map { Site(name: $0.displayName, kinds: kinds($0.dataTypes)) }.sorted { $0.name < $1.name }
    }

    /// The Mac's labels for a record's data types.
    static func kinds(_ types: Set<String>) -> [String] {
        var kinds: [String] = []
        if types.contains(WKWebsiteDataTypeCookies) { kinds.append("Cookies") }
        if !types.isDisjoint(with: [WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases,
                                    WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeFileSystem]) { kinds.append("Storage") }
        if !types.isDisjoint(with: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                                    WKWebsiteDataTypeOfflineWebApplicationCache]) { kinds.append("Cache") }
        if types.contains(WKWebsiteDataTypeServiceWorkerRegistrations) { kinds.append("Service Workers") }
        if kinds.isEmpty { kinds.append("Other Data") }
        return kinds
    }

    /// Removes the data of `names` (nil: every site). Returns how many sites were removed.
    @discardableResult
    static func remove(_ names: Set<String>?) async -> Int {
        if let names {
            LoginSync.shared.engine?.beginLocalClear(sites: Set(names.map(SiteOrigin.registrable)))
        } else {
            LoginSync.willClearLocally()
        }
        let records = await store.dataRecords(ofTypes: types)
        let doomed = records.filter { names?.contains($0.displayName) ?? true }
        await store.removeData(ofTypes: types, for: doomed)
        return doomed.count
    }
}

/// The list: searchable, swipe (or Edit) to remove a site, Remove All with confirmation.
@MainActor
final class SiteDataViewController: UITableViewController, UISearchResultsUpdating {
    private var sites: [SiteData.Site] = []
    private var shown: [SiteData.Site] = []
    private var loaded = false
    private let search = UISearchController(searchResultsController: nil)

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Cookies and Site Data"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = editButtonItem
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Search Sites"
        search.searchBar.autocapitalizationType = .none
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        tableView.accessibilityIdentifier = "siteDataList"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "remove")
        filter()
        Task { await reload() }
    }

    private func reload() async {
        sites = await SiteData.sites()
        loaded = true
        filter()
    }

    private func filter() {
        let query = (search.searchBar.text ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        shown = query.isEmpty ? sites : sites.filter { $0.name.contains(query) }
        tableView.reloadData()
        editButtonItem.isEnabled = !sites.isEmpty
        if sites.isEmpty, isEditing { setEditing(false, animated: true) }
        if !loaded {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            tableView.backgroundView = spinner
        } else {
            tableView.backgroundView = shown.isEmpty ? emptyLabel(sites.isEmpty ? "No Website Data" : "No Matching Sites") : nil
        }
    }

    private func emptyLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = Design.font(.title3, weight: .semibold)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Design.textSecondary
        label.textAlignment = .center
        return label
    }

    func updateSearchResults(for searchController: UISearchController) { filter() }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { shown.isEmpty ? 0 : 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? shown.count : 1 }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? "Removing a site’s data may sign you out of it." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 1 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "remove", for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = isFiltering ? "Remove Matching Sites" : "Remove All Website Data"
            content.textProperties.color = .systemRed
            content.textProperties.alignment = .center
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "siteData.removeAll"
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "site") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "site")
        let site = shown[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = site.name
        content.textProperties.font = Design.font(.body)
        content.secondaryText = site.kinds.joined(separator: ", ")
        content.secondaryTextProperties.color = Design.textSecondary
        content.secondaryTextProperties.font = Design.font(.subheadline)
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.accessibilityIdentifier = "siteData.\(site.name)"
        return cell
    }

    private var isFiltering: Bool { !(search.searchBar.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { indexPath.section == 0 }

    override func tableView(_ tableView: UITableView, titleForDeleteConfirmationButtonForRowAt indexPath: IndexPath) -> String? { "Remove" }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        let site = shown.remove(at: indexPath.row)
        sites.removeAll { $0 == site }
        if shown.isEmpty { filter() } else { tableView.deleteRows(at: [indexPath], with: .automatic) }
        Task { await SiteData.remove([site.name]) }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        let matching = isFiltering ? Set(shown.map(\.name)) : nil
        let alert = UIAlertController(title: matching == nil ? "Remove all website data?" : "Remove data of \(shown.count) sites?",
                                      message: "You will be signed out of \(matching == nil ? "most sites" : "them").", preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: matching == nil ? "Remove All" : "Remove", style: .destructive) { [weak self] _ in
            Task {
                await SiteData.remove(matching)
                await self?.reload()
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = alert.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
        }
        present(alert, animated: true)
    }
}
