import UIKit

extension Preferences {
    /// Also block AdGuard's CNAME-cloaked trackers (the Mac's "Block disguised trackers"; off by
    /// default: about 50 MB more in every page's process). BlockerBridge applies it.
    var blockCloakedTrackers: Bool { get { bool("blockCloakedTrackers") } set { set(newValue, for: "blockCloakedTrackers") } }
}

/// Settings ▸ Privacy: the blocking switches (Global Privacy Control joins them), then the
/// pages: Privacy Report, the ad blocker's exceptions and filter lists (Cookies and Site
/// Data joins them). Clear History and Website Data follows (GeneralSettings).
@MainActor
enum ShieldsSettings {
    static func register() {
        let prefs = Preferences.shared
        SettingsRegistry.register(order: SettingsRegistry.Order.privacy) {
            SettingsRegistry.Section(
                title: "Privacy",
                footer: "Blocking disguised trackers uses more memory on every page.",
                rows: [
                    .toggle(title: "Block Ads & Trackers", symbol: "shield.lefthalf.filled",
                            get: { prefs.adBlocking }, set: { prefs.adBlocking = $0 }),
                    .toggle(title: "Hide Cookie Notices", symbol: "eye.slash",
                            get: { prefs.blockCookieBanners }, set: { prefs.blockCookieBanners = $0 }),
                    .toggle(title: "Block Disguised Trackers", symbol: "theatermasks",
                            get: { prefs.blockCloakedTrackers }, set: { prefs.blockCloakedTrackers = $0 }),
                    .toggle(title: "Block Pop-ups", symbol: "rectangle.on.rectangle.slash",
                            get: { prefs.blockPopups }, set: { prefs.blockPopups = $0 }),
                    .choice(title: "Link Tracking Protection", symbol: "link",
                            options: LinkTrackingProtection.Mode.allCases.map(\.title),
                            get: { LinkTrackingProtection.mode.rawValue },
                            set: { LinkTrackingProtection.mode = LinkTrackingProtection.Mode(rawValue: $0) ?? .allBrowsing }),
                ],
                keywords: ["Ad Blocker", "Shields", "Trackers", "CNAME"])
        }
        SettingsRegistry.register(order: SettingsRegistry.Order.privacyPages) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .link(title: "Privacy Report", symbol: "chart.bar.xaxis", detail: { nil }, open: { PrivacyReportViewController() }),
                .link(title: "Ad Blocker Exceptions", symbol: "list.bullet",
                      detail: { let count = WebEngine.shared.blocker.disabledSites.count; return count == 0 ? nil : "\(count)" },
                      open: { ShieldsExceptionsViewController() }),
                .link(title: "Filter Lists", symbol: "line.3.horizontal.decrease.circle", detail: { nil },
                      open: { ShieldsFilterListsViewController() }),
            ])
        }
    }
}

// MARK: - Exceptions

/// Sites with the ad blocker turned off (swipe to turn it back on; add one by name).
@MainActor
final class ShieldsExceptionsViewController: UITableViewController {
    private var sites: [String] = []
    private var observer: NSObjectProtocol?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Ad Blocker Exceptions"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = editButtonItem
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        reload()
        observer = NotificationCenter.default.addObserver(forName: SiteBlocking.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func reload() {
        sites = WebEngine.shared.blocker.disabledSites
        tableView.reloadData()
        navigationItem.rightBarButtonItem?.isEnabled = !sites.isEmpty
        if sites.isEmpty, isEditing { setEditing(false, animated: true) }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? sites.count : 1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0 else { return nil }
        return sites.isEmpty
            ? "Sites where you turn off the ad blocker (page menu ▸ Turn Off Ad Blocker) appear here."
            : "The ad blocker is off on these sites and their subdomains. Swipe to turn it back on."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.cell()
        if indexPath.section == 0 {
            content.text = sites[indexPath.row]
            content.image = UIImage(systemName: "shield.slash")
            content.imageProperties.tintColor = .secondaryLabel
            cell.accessibilityHint = "Swipe up or down to turn the ad blocker back on for this site."
        } else {
            content.text = "Add Website…"
            content.textProperties.color = Design.accent
            content.image = UIImage(systemName: "plus.circle.fill")
            content.imageProperties.tintColor = Design.accent
            cell.accessibilityTraits = .button
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { indexPath.section == 0 }

    override func tableView(_ tableView: UITableView, titleForDeleteConfirmationButtonForRowAt indexPath: IndexPath) -> String? {
        "Turn On"
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, indexPath.row < sites.count else { return }
        let site = sites.remove(at: indexPath.row)
        WebEngine.shared.blocker.setEnabled(true, for: site, persistent: true)
        tableView.deleteRows(at: [indexPath], with: .automatic)
        NotificationCenter.default.post(name: SiteBlocking.didChange, object: nil)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        let alert = UIAlertController(title: "Turn Off Ad Blocker", message: "For a website and its subdomains, e.g. example.com.",
                                      preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "example.com"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Add", style: .default) { [weak alert] _ in
            guard let site = Self.site(from: alert?.textFields?.first?.text ?? "") else { return }
            SiteBlocking.disable(site: site)
        })
        present(alert, animated: true)
    }

    /// "https://www.bbc.co.uk/news" → "bbc.co.uk"; nil for text that is no host.
    static func site(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let host = URL(string: trimmed.contains("://") ? trimmed : "https://" + trimmed)?.host ?? trimmed
        guard host.contains("."), !host.contains(" ") else { return nil }
        return BlockerBridge.site(for: host)
    }
}

// MARK: - Filter lists

/// The lists, when they were updated, and "Update Now".
@MainActor
final class ShieldsFilterListsViewController: UITableViewController {
    private enum Section: Int, CaseIterable { case status, update, ads, cookies }
    private var updating = false
    private var updateMessage: String?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    static func shortStatus() -> String {
        let status = WebEngine.shared.blocker.status
        guard status.ready else { return "Preparing…" }
        guard let date = status.listsUpdated else { return status.bundled ? "Built in" : "" }
        return date.formatted(.relative(presentation: .named))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Filter Lists"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        if !WebEngine.shared.blocker.isReady {
            Task { @MainActor [weak self] in
                await WebEngine.shared.blocker.whenReady()
                self?.tableView.reloadData()
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    private var lists: [(name: String, component: String)] { WebEngine.shared.blocker.status.filterLists }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .status: 4
        case .update: 1
        case .ads: lists.filter { $0.component != "cookies" }.count
        case .cookies: lists.filter { $0.component == "cookies" }.count
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .status, .update: nil
        case .ads: "Ads & Trackers"
        case .cookies: "Cookie Notices"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .update: updateMessage ?? "Kite checks for new lists about once a day, also in the background."
        case .cookies: Preferences.shared.blockCookieBanners ? nil : "Off (Settings ▸ Hide Cookie Notices)."
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.accessoryView = nil
        cell.selectionStyle = .none
        let status = WebEngine.shared.blocker.status
        var content = UIListContentConfiguration.valueCell()
        switch Section(rawValue: indexPath.section)! {
        case .status:
            let rows: [(String, String)] = [
                ("Status", status.ready ? "Active" : "Preparing…"),
                ("Rules", status.ready ? "\(status.rules.formatted()) in \(status.lists) lists" : "Preparing…"),
                ("Lists From", status.bundled ? "Built into Kite" : "Downloaded"),
                ("Last Checked", status.lastCheck.map { $0.formatted(.relative(presentation: .named)) } ?? "Never"),
            ]
            content.text = rows[indexPath.row].0
            content.secondaryText = rows[indexPath.row].1
        case .update:
            content = UIListContentConfiguration.cell()
            content.text = updating ? "Checking for Updates…" : "Update Now"
            content.textProperties.color = updating ? .secondaryLabel : Design.accent
            cell.selectionStyle = updating ? .none : .default
            cell.accessibilityTraits = updating ? [.button, .notEnabled] : .button
            if updating {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        case .ads, .cookies:
            let component = indexPath.section == Section.cookies.rawValue
            let names = lists.filter { ($0.component == "cookies") == component }
            content = UIListContentConfiguration.cell()
            content.text = names[indexPath.row].name
            content.textProperties.numberOfLines = 0
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == Section.update.rawValue, !updating else { return }
        updating = true
        updateMessage = nil
        tableView.reloadSections([Section.update.rawValue], with: .none)
        Task { @MainActor [weak self] in
            let message = await WebEngine.shared.blocker.updateLists()
            guard let self else { return }
            self.updating = false
            self.updateMessage = message
            self.tableView.reloadData()
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }
}
