import UIKit

/// Settings: a native grouped table built from `SettingsRegistry` (every part of the app
/// registers its sections), in Kite's look: the indigo accent, rows with symbol badges tinted
/// by area (search, autofill, tabs, privacy, websites, performance). Sub-pages with switches
/// and choices (`Row.page`: iCloud Sync, About) are the same controller over their own
/// sections, and search finds their rows. Rows are diffed: a row that appears or goes
/// animates, a changed value updates in place, a switch is never rebuilt under the finger.
@MainActor
class SettingsViewController: UITableViewController, UISearchResultsUpdating {
    /// One section as shown: `key` identifies it across refreshes, `tint` colors its badges.
    struct Group {
        let key: Int
        let tint: UIColor
        let section: SettingsRegistry.Section
    }

    private struct Item: Hashable {
        let group: Int
        let title: String
        /// Rows with the same title in one section (none today) stay distinct.
        let copy: Int
    }

    private let source: () -> [Group]
    private let isRoot: Bool
    private let showsHeader: Bool
    private var groups: [Group] = []
    private var dataSource: UITableViewDiffableDataSource<Int, Item>!
    private var observers: [NSObjectProtocol] = []
    private var refreshPending = false
    private var query = ""
    private lazy var header = SettingsHeaderView()
    private var ticker: Timer?

    // MARK: Presentation

    /// The Settings sheet of each window, kept while the window lives so it reopens where
    /// it was left (scroll position, sub-page), as the Settings app does.
    private static let kept = NSMapTable<BrowserViewController, UINavigationController>.weakToStrongObjects()

    static func present(in browser: BrowserViewController) {
        let navigation: UINavigationController
        if let old = kept.object(forKey: browser), old.presentingViewController == nil {
            navigation = old
        } else {
            navigation = UINavigationController(rootViewController: SettingsViewController())
            navigation.navigationBar.prefersLargeTitles = true
            navigation.view.tintColor = Design.accent
            kept.setObject(navigation, forKey: browser)
        }
        sheetStyle(navigation)
        browser.presentOnTop(navigation)
    }

    /// A form sheet in a regular-width window (iPad, an unfolded iPhone Duo), a full-height
    /// sheet in a compact one, chosen by UIKit from the window's size class at every moment:
    /// folding or resizing with Settings open adapts the sheet in place, keeping its pages.
    static func sheetStyle(_ navigation: UINavigationController, size: CGSize = CGSize(width: 540, height: 720)) {
        navigation.modalPresentationStyle = .formSheet
        navigation.preferredContentSize = size
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersEdgeAttachedInCompactHeight = true
            sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = true
        }
    }

    /// Settings itself: every registered section.
    convenience init() {
        self.init(title: "Settings", root: true, groups: { SettingsViewController.rootGroups() })
    }

    /// The registered sections as the list shows them: a section that `joinsPrevious` is part of
    /// the group before it (its rows after that group's, its footer after that group's footer).
    static func rootGroups() -> [Group] {
        var groups: [Group] = []
        for (index, entry) in SettingsRegistry.sections.enumerated() {
            let section = entry.make()
            if section.joinsPrevious, let last = groups.last {
                var merged = last.section
                merged.rows += section.rows
                merged.footer = [merged.footer, section.footer].compactMap { $0 }.joined(separator: "\n\n").nilIfEmpty
                merged.keywords += section.keywords
                groups[groups.count - 1] = Group(key: last.key, tint: last.tint, section: merged)
            } else {
                groups.append(Group(key: index, tint: badgeColor(order: entry.order), section: section))
            }
        }
        return groups
    }

    /// A sub-page. `sections` returns the same sections every time, in the same order; one
    /// without rows is hidden (so rows and sections that depend on a state come and go animated).
    convenience init(title: String, tint: UIColor? = nil, kiteHeader: Bool = false, sections: @escaping () -> [SettingsRegistry.Section]) {
        self.init(title: title, root: false, kiteHeader: kiteHeader, groups: {
            sections().enumerated().map { Group(key: $0.offset, tint: tint ?? Design.accent, section: $0.element) }
        })
    }

    /// `kiteHeader`: the Kite mark, name and version above the list (About).
    init(title: String, root: Bool, kiteHeader: Bool = false, groups source: @escaping () -> [Group]) {
        self.source = source
        isRoot = root
        showsHeader = kiteHeader
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(SettingsCell.self, forCellReuseIdentifier: SettingsCell.reuseID)
        tableView.register(SettingsHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: SettingsHeaderFooterView.reuseID)
        tableView.sectionHeaderHeight = UITableView.automaticDimension
        tableView.sectionFooterHeight = UITableView.automaticDimension
        tableView.estimatedSectionHeaderHeight = 38
        tableView.estimatedSectionFooterHeight = 38
        tableView.keyboardDismissMode = .onDrag
        // A wide compact window (the inner display of an iPhone Duo) keeps rows to a readable width.
        tableView.cellLayoutMarginsFollowReadableWidth = true
        dataSource = UITableViewDiffableDataSource(tableView: tableView) { [weak self] tableView, indexPath, item in
            let cell = tableView.dequeueReusableCell(withIdentifier: SettingsCell.reuseID, for: indexPath) as! SettingsCell
            if let self, let (group, row) = self.lookup(item) { self.configure(cell, row: row, tint: group.tint) }
            return cell
        }
        dataSource.defaultRowAnimation = .fade
        if isRoot {
            tableView.accessibilityIdentifier = "settingsTable"
            navigationItem.largeTitleDisplayMode = .always
            navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
            let search = UISearchController(searchResultsController: nil)
            search.searchResultsUpdater = self
            search.obscuresBackgroundDuringPresentation = false
            search.searchBar.placeholder = "Search"
            navigationItem.searchController = search
            navigationItem.hidesSearchBarWhenScrolling = false
        } else {
            navigationItem.largeTitleDisplayMode = .never
        }
        if showsHeader { tableView.tableHeaderView = header }
        for name in [Notification.Name.preferencesDidChange, SettingsRegistry.didChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setNeedsRefresh() }
            })
        }
        refresh(animated: false)
    }

    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh(animated: false)
        // Relative times ("Synced 2 min ago") stay current while a sub-page is open (the main
        // list shows none).
        guard !isRoot else { return }
        // A back swipe that was cancelled calls this again without viewDidDisappear: never a
        // second timer (the first would keep firing every 30 s after the page is gone).
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.refresh(animated: true)
            }
        }
        ticker?.tolerance = 5
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ticker?.invalidate()
        ticker = nil
        // A sheet reopened later starts without the search it was closed with.
        if navigationController?.presentingViewController == nil, let search = navigationItem.searchController, search.isActive {
            search.isActive = false
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard tableView.tableHeaderView === header else { return }
        let height = header.systemLayoutSizeFitting(CGSize(width: tableView.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                                                    withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        if abs(header.frame.height - height) > 0.5 || header.frame.width != tableView.bounds.width {
            header.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: height)
            tableView.tableHeaderView = header
        }
    }

    // MARK: Contents

    private func setNeedsRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.refresh(animated: true)
        }
    }

    /// Reads the sections again and shows the difference.
    private func refresh(animated: Bool) {
        guard dataSource != nil else { return }
        groups = filtered(source())
        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        for group in groups {
            snapshot.appendSections([group.key])
            snapshot.appendItems(items(of: group), toSection: group.key)
        }
        let existing = Set(dataSource.snapshot().itemIdentifiers)
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(existing.contains))
        let animate = animated && view.window != nil
        dataSource.apply(snapshot, animatingDifferences: animate)
        updateHeadersAndFooters(animated: animate)
        contentUnavailableConfiguration = !query.isEmpty && groups.isEmpty ? UIContentUnavailableConfiguration.search() : nil
    }

    private func items(of group: Group) -> [Item] {
        var seen: [String: Int] = [:]
        return group.section.rows.map { row in
            let copy = seen[row.title, default: 0]
            seen[row.title] = copy + 1
            return Item(group: group.key, title: row.title, copy: copy)
        }
    }

    private func lookup(_ item: Item) -> (Group, SettingsRegistry.Row)? {
        guard let group = groups.first(where: { $0.key == item.group }) else { return nil }
        let matches = group.section.rows.filter { $0.title == item.title }
        return matches.indices.contains(item.copy) ? (group, matches[item.copy]) : nil
    }

    private func row(at indexPath: IndexPath) -> SettingsRegistry.Row? {
        dataSource.itemIdentifier(for: indexPath).flatMap(lookup)?.1
    }

    private func filtered(_ all: [Group]) -> [Group] {
        Self.search(all, query: query)
    }

    /// Search: sections whose title or keywords match, whole; else the rows that match. Then
    /// the matching rows of sub-pages (`Row.page`, any depth), each page's under its title, so
    /// a switch on a sub-page can be used right in the results. Footers are left out while
    /// searching. An empty query: every section that has rows.
    static func search(_ all: [Group], query: String) -> [Group] {
        let visible = all.filter { !$0.section.rows.isEmpty }
        guard !query.isEmpty else { return visible }
        var results: [Group] = []
        var pages: [Group] = []
        for group in visible {
            var section = group.section
            let names = [section.title].compactMap { $0 } + section.keywords
            if !names.contains(where: { $0.localizedStandardContains(query) }) {
                section.rows = section.rows.filter { $0.title.localizedStandardContains(query) }
            }
            section.footer = nil
            if !section.rows.isEmpty { results.append(Group(key: group.key, tint: group.tint, section: section)) }
            collectPages(in: group.section.rows, tint: group.tint, query: query, key: 1_000 * (group.key + 1), into: &pages)
        }
        return results + pages
    }

    /// The rows of each sub-page in `rows` (and theirs) that match, one group per page.
    private static func collectPages(in rows: [SettingsRegistry.Row], tint: UIColor, query: String, key: Int, into pages: inout [Group], depth: Int = 0) {
        guard depth < 3 else { return }
        for (index, row) in rows.enumerated() {
            guard case .page(let title, _, _, _, let sections) = row else { continue }
            let all = sections()
            let matches = all.flatMap(\.rows).filter { $0.title.localizedStandardContains(query) }
            let pageKey = key * 100 + index + 1
            if !matches.isEmpty {
                pages.append(Group(key: pageKey, tint: tint, section: SettingsRegistry.Section(title: title, footer: nil, rows: matches)))
            }
            collectPages(in: all.flatMap(\.rows), tint: tint, query: query, key: pageKey, into: &pages, depth: depth + 1)
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text?.trimmingCharacters(in: .whitespaces) ?? ""
        guard text != query else { return }
        query = text
        if showsHeader { tableView.tableHeaderView = text.isEmpty ? header : nil }
        refresh(animated: true)
    }

    // MARK: Headers and footers

    private func group(at section: Int) -> Group? {
        let keys = dataSource.snapshot().sectionIdentifiers
        guard keys.indices.contains(section) else { return nil }
        return groups.first { $0.key == keys[section] }
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let title = group(at: section)?.section.title else { return nil }
        let view = tableView.dequeueReusableHeaderFooterView(withIdentifier: SettingsHeaderFooterView.reuseID) as? SettingsHeaderFooterView
        view?.show(title, footer: false)
        return view
    }

    override func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? {
        guard let footer = group(at: section)?.section.footer else { return nil }
        let view = tableView.dequeueReusableHeaderFooterView(withIdentifier: SettingsHeaderFooterView.reuseID) as? SettingsHeaderFooterView
        view?.show(footer, footer: true)
        return view
    }

    /// Sections that stayed keep their header and footer views: a changed text is set in place
    /// and the height change animates with the rows. (A section's footer is either always there
    /// or never: its text may change, its presence doesn't.)
    private func updateHeadersAndFooters(animated: Bool) {
        var changed = false
        for index in 0..<tableView.numberOfSections {
            guard let group = group(at: index) else { continue }
            if let view = tableView.headerView(forSection: index) as? SettingsHeaderFooterView, let title = group.section.title {
                changed = view.show(title, footer: false) || changed
            }
            if let view = tableView.footerView(forSection: index) as? SettingsHeaderFooterView, let footer = group.section.footer {
                changed = view.show(footer, footer: true) || changed
            }
        }
        guard changed else { return }
        if animated { tableView.performBatchUpdates(nil) } else { UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) } }
    }

    // MARK: Rows

    static func badgeColor(order: Int) -> UIColor {
        typealias Order = SettingsRegistry.Order
        switch order {
        case ..<Order.autofill: return Design.accent                          // general, search
        case ..<Order.tabs: return Design.rgb(0x8E8E93)                       // autofill, sync
        case ..<Order.privacy: return Design.rgb(0x5B6B8C)                    // tabs, start page (the icon's slate)
        case ..<Order.websites: return Design.shield                          // privacy, ad blocking
        case ..<Order.performance: return Design.rgb(0x3A3F55)                // websites
        case ..<Order.importExport: return Design.rgb(0xE0912F)               // performance (warm, like a lit bolt)
        case ..<Order.about: return Design.rgb(0x3A3F55)                     // import, advanced
        default: return Design.accent                                         // about
        }
    }

    private func configure(_ cell: SettingsCell, row: SettingsRegistry.Row, tint: UIColor) {
        cell.reset()
        switch row {
        case .toggle(let title, let symbol, let get, let set):
            cell.show(title: title, symbol: symbol, color: tint)
            cell.showSwitch(on: get(), title: title) { [weak self] on in
                set(on)
                self?.setNeedsRefresh()
            }
        case .choice(let title, let symbol, let options, let get, let set):
            let current = get()
            let detail = options.indices.contains(current) ? options[current] : nil
            if options.count <= 4 {
                // Short lists: a pop-up button in the row (iOS Settings style).
                cell.show(title: title, symbol: symbol, color: tint)
                let button = UIButton(configuration: .plain())
                button.configuration?.contentInsets = .zero
                button.configuration?.indicator = .popup
                button.tintColor = Design.textSecondary
                button.showsMenuAsPrimaryAction = true
                button.changesSelectionAsPrimaryAction = true
                button.menu = UIMenu(children: options.enumerated().map { index, option in
                    UIAction(title: option, state: index == current ? .on : .off) { [weak self] _ in
                        set(index)
                        self?.setNeedsRefresh()
                    }
                })
                button.accessibilityLabel = title
                button.sizeToFit()
                cell.accessoryView = button
                cell.selectionStyle = .none
            } else {
                cell.show(title: title, symbol: symbol, color: tint, detail: detail)
                cell.accessoryType = .disclosureIndicator
            }
        case .action(let title, let symbol, let destructive, _):
            cell.show(title: title, symbol: symbol, color: destructive ? .systemRed : tint,
                      titleColor: destructive ? .systemRed : Design.accent)
            cell.accessibilityTraits = .button
        case .link(let title, let symbol, let detail, _), .page(let title, let symbol, let detail, _, _):
            cell.show(title: title, symbol: symbol, color: tint, detail: detail())
            cell.accessoryType = .disclosureIndicator
        case .info(let title, let detail):
            cell.show(title: title, symbol: nil, color: tint, detail: detail())
            cell.selectionStyle = .none
        case .option(let title, let subtitle, let selected, _):
            cell.showOption(title: title, subtitle: subtitle, selected: selected())
        case .disabled(let row):
            configure(cell, row: row, tint: tint)
            cell.disable()
        }
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        switch row(at: indexPath) {
        case .choice(_, _, let options, _, _): options.count > 4
        case .action, .link, .page, .option: true
        default: false
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch row(at: indexPath) {
        case .choice(let title, _, let options, let get, let set) where options.count > 4:
            let chooser = ChoiceViewController(title: title, options: options, selected: get()) { [weak self] index in
                set(index)
                self?.setNeedsRefresh()
            }
            navigationController?.pushViewController(chooser, animated: true)
        case .action(_, _, _, let run):
            run(self)
        case .link(_, _, _, let open):
            navigationController?.pushViewController(open(), animated: true)
        case .page(let title, _, _, let kiteHeader, let sections):
            navigationController?.pushViewController(SettingsViewController(title: title, kiteHeader: kiteHeader, sections: sections), animated: true)
        case .option(_, _, let selected, let select):
            guard !selected() else { return }
            select()
            setNeedsRefresh()
        default: break
        }
    }
}

/// A settings row: badge, title, detail; accessory set per row kind.
@MainActor
final class SettingsCell: UITableViewCell {
    static let reuseID = "SettingsCell"
    /// Kept across reconfigurations, so a refresh never replaces a switch mid-flip.
    private lazy var toggle: UISwitch = {
        let toggle = UISwitch()
        toggle.onTintColor = Design.accent
        toggle.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onToggle?(self.toggle.isOn)
        }, for: .valueChanged)
        return toggle
    }()
    private var onToggle: ((Bool) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .value1, reuseIdentifier: reuseIdentifier)
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        accessoryView = nil
        accessoryType = .none
        selectionStyle = .default
        contentConfiguration = nil
        onToggle = nil
        isUserInteractionEnabled = true
        accessibilityTraits = .none
        toggle.isEnabled = true
    }

    func show(title: String, symbol: String?, color: UIColor, detail: String? = nil, titleColor: UIColor? = nil) {
        var content = UIListContentConfiguration.valueCell()
        content.text = title
        content.textProperties.color = titleColor ?? Design.textPrimary
        content.textProperties.font = Design.font(.body)
        content.secondaryText = detail
        content.secondaryTextProperties.color = Design.textSecondary
        if let symbol {
            content.image = Self.badge(symbol, color: color)
            content.imageProperties.reservedLayoutSize = CGSize(width: 30, height: 30)
            content.imageToTextPadding = 14
        }
        contentConfiguration = content
        accessibilityLabel = [title, detail].compactMap { $0 }.joined(separator: ", ")
    }

    func showSwitch(on: Bool, title: String, changed: @escaping (Bool) -> Void) {
        if toggle.isOn != on { toggle.setOn(on, animated: window != nil) }
        toggle.accessibilityLabel = title
        onToggle = changed
        accessoryView = toggle
        selectionStyle = .none
    }

    /// A choice spelled out: title, its explanation under it, a checkmark when chosen.
    func showOption(title: String, subtitle: String?, selected: Bool) {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = title
        content.textProperties.font = Design.font(.body)
        content.secondaryText = subtitle
        content.secondaryTextProperties.font = Design.font(.subheadline)
        content.secondaryTextProperties.color = Design.textSecondary
        content.textToSecondaryTextVerticalPadding = 3
        content.directionalLayoutMargins.top = 11
        content.directionalLayoutMargins.bottom = 11
        contentConfiguration = content
        accessoryType = selected ? .checkmark : .none
        accessibilityLabel = [title, subtitle].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = selected ? [.button, .selected] : .button
    }

    /// Dimmed and inert (the row's state doesn't allow it now).
    func disable() {
        if var content = contentConfiguration as? UIListContentConfiguration {
            content.textProperties.color = Design.textTertiary
            content.imageProperties.tintColor = nil
            contentConfiguration = content
        }
        toggle.isEnabled = false
        selectionStyle = .none
        isUserInteractionEnabled = false
        accessibilityTraits.insert(.notEnabled)
    }

    private static var badges: [String: UIImage] = [:]

    /// A white symbol on a rounded square (29 pt, continuous corners), cached.
    static func badge(_ symbol: String, color: UIColor) -> UIImage? {
        let key = symbol + color.description
        if let cached = badges[key] { return cached }
        let size = CGSize(width: 29, height: 29)
        let renderer = UIGraphicsImageRenderer(size: size)
        let configuration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let glyph = (UIImage(systemName: symbol, withConfiguration: configuration) ?? UIImage(systemName: "gearshape", withConfiguration: configuration))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        let image = renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 7)
            // A light top-to-bottom sheen, like the app icon's gradient.
            color.setFill()
            path.fill()
            if let context = UIGraphicsGetCurrentContext(),
               let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: [UIColor(white: 1, alpha: 0.18).cgColor, UIColor(white: 1, alpha: 0).cgColor] as CFArray,
                                         locations: [0, 1]) {
                context.saveGState()
                path.addClip()
                context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
                context.restoreGState()
            }
            if let glyph {
                let fit = min(19 / glyph.size.width, 19 / glyph.size.height, 1)
                let glyphSize = CGSize(width: glyph.size.width * fit, height: glyph.size.height * fit)
                glyph.draw(in: CGRect(x: (size.width - glyphSize.width) / 2, y: (size.height - glyphSize.height) / 2,
                                      width: glyphSize.width, height: glyphSize.height))
            }
        }
        badges[key] = image
        return image
    }
}

/// A section's header or footer in the system's grouped style; its text can change in place.
@MainActor
final class SettingsHeaderFooterView: UITableViewHeaderFooterView {
    static let reuseID = "SettingsHeaderFooter"
    private var shown: (String, Bool)?

    /// Returns whether the text changed.
    @discardableResult
    func show(_ text: String, footer: Bool) -> Bool {
        if let shown, shown == (text, footer) { return false }
        shown = (text, footer)
        var content = footer ? UIListContentConfiguration.groupedFooter() : UIListContentConfiguration.groupedHeader()
        content.text = text
        contentConfiguration = content
        return true
    }
}

/// A list to pick one option from (long choices such as the search engine).
@MainActor
final class ChoiceViewController: UITableViewController {
    private let options: [String]
    private var selected: Int
    private let onSelect: (Int) -> Void

    init(title: String, options: [String], selected: Int, onSelect: @escaping (Int) -> Void) {
        self.options = options
        self.selected = selected
        self.onSelect = onSelect
        super.init(style: .insetGrouped)
        self.title = title
        navigationItem.largeTitleDisplayMode = .never
        tableView.cellLayoutMarginsFollowReadableWidth = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { options.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "choice") ?? UITableViewCell(style: .default, reuseIdentifier: "choice")
        var content = UIListContentConfiguration.cell()
        content.text = options[indexPath.row]
        cell.contentConfiguration = content
        mark(cell, selected: indexPath.row == selected)
        return cell
    }

    private func mark(_ cell: UITableViewCell, selected: Bool) {
        cell.accessoryType = selected ? .checkmark : .none
        cell.accessibilityTraits = selected ? [.button, .selected] : .button
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row != selected else { return }
        if let old = tableView.cellForRow(at: IndexPath(row: selected, section: 0)) { mark(old, selected: false) }
        if let new = tableView.cellForRow(at: indexPath) { mark(new, selected: true) }
        selected = indexPath.row
        onSelect(indexPath.row)
    }
}

// MARK: Kite header and mark

/// The top of About: the Kite mark on the icon's white → slate tile, name, version.
@MainActor
final class SettingsHeaderView: UIView {
    private let tile = KiteTileView()
    private let nameLabel = UILabel()
    private let versionLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        nameLabel.text = "Kite"
        nameLabel.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: Design.rounded(24, weight: .bold))
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = Design.textPrimary
        versionLabel.text = "Version \(AboutKite.version)"
        versionLabel.font = Design.font(.subheadline)
        versionLabel.adjustsFontForContentSizeCategory = true
        versionLabel.textColor = Design.textSecondary
        let stack = UIStackView(arrangedSubviews: [tile, nameLabel, versionLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 2
        stack.setCustomSpacing(10, after: tile)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 60),
            tile.heightAnchor.constraint(equalToConstant: 60),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
        ])
        isAccessibilityElement = true
        accessibilityLabel = "Kite, version \(AboutKite.version)"
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// The app icon's look in code: a rounded tile with the icon's white → slate gradient
/// (dark: slate → near black) and the Kite mark (docs/logo/kite-mark.svg) drawn on it.
@MainActor
final class KiteTileView: UIView {
    private let gradient = CAGradientLayer()
    private let mark = CAShapeLayer()
    private let tail = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.addSublayer(gradient)
        layer.addSublayer(mark)
        tail.fillColor = UIColor.clear.cgColor
        tail.lineCap = .round
        layer.addSublayer(tail)
        isAccessibilityElement = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KiteTileView, _: UITraitCollection) in self.updateColors() }
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        gradient.colors = (dark ? [Design.rgb(0x3A3E4D), Design.rgb(0x15161C)] : [Design.rgb(0xFFFFFF), Design.rgb(0xDCE1EC)]).map(\.cgColor)
        let ink = dark ? UIColor.white : Design.rgb(0x1B1C24)
        mark.fillColor = ink.cgColor
        tail.strokeColor = ink.cgColor
        layer.borderWidth = dark ? 0 : 1 / UIScreen.main.scale
        layer.borderColor = Design.tileStroke.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.width
        layer.cornerRadius = size * 0.225
        gradient.frame = bounds
        // The mark's own coordinates (viewBox 136.5 165.8 771 771), scaled into 70 % of the tile.
        let scale = size * 0.7 / 771
        let origin = CGPoint(x: size * 0.15 - 136.5 * scale, y: size * 0.15 - 165.8 * scale)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        // The kite: a quadrilateral, with its two spars cut out as thin gaps.
        let body = UIBezierPath()
        body.move(to: p(475.1, 189.8)); body.addLine(to: p(729.6, 326.2)); body.addLine(to: p(615.9, 754.5)); body.addLine(to: p(314.4, 429.8)); body.close()
        let cut = CGMutablePath()
        for (a, b) in [(p(475.1, 189.8), p(598.9, 686.6)), (p(314.4, 429.8), p(729.6, 326.2))] {
            let line = CGMutablePath()
            line.move(to: a); line.addLine(to: b)
            cut.addPath(line.copy(strokingWithWidth: 20 * scale, lineCap: .butt, lineJoin: .miter, miterLimit: 10))
        }
        mark.path = body.cgPath.subtracting(cut)
        // The tail: a ribbon curving down and to the left.
        let ribbon = UIBezierPath()
        ribbon.move(to: p(608.6, 726))
        ribbon.addCurve(to: p(384, 906), controlPoint1: p(590, 840), controlPoint2: p(560, 902))
        tail.path = ribbon.cgPath
        tail.lineWidth = 22 * scale
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
