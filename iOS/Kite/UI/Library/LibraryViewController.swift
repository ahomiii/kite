import UIKit

/// Safari's library sheet: Bookmarks / Reading List / History, switched by a segmented
/// control in the navigation bar, with search, swipe actions, edit mode (reorder,
/// delete, rename) and context menus (open in a new / private tab, copy, delete).
/// iPhone: a sheet with medium and large detents; iPad: a form sheet. Bookmark folders
/// push another instance showing that folder.
@MainActor
final class LibraryViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating {
    enum Mode: Int, CaseIterable {
        case bookmarks, readingList, history
        var title: String { ["Bookmarks", "Reading List", "History"][rawValue] }
        var symbol: String { ["book", "eyeglasses", "clock"][rawValue] }
    }

    static let modeKey = "libraryMode"

    weak var browser: BrowserViewController?
    private(set) var mode: Mode
    /// A pushed bookmarks folder (nil: the root list with the mode switch).
    private let folder: BookmarkStore.Node?
    let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let segments = UISegmentedControl()
    private let searchController = UISearchController(searchResultsController: nil)
    private var searchText = ""

    // Data per mode.
    private var bookmarkRows: [BookmarkStore.Node] = []
    private var readingRows: [ReadingList.Item] = []
    private var historySections: [(title: String, entries: [HistoryStore.Entry])] = []
    private var historyCount = 0
    private var historyComplete = false
    private var historyLoading = false
    private var historyGeneration = 0
    private static let historyPage = 250
    private var showUnreadOnly = false
    private var dataObserver: NSObjectProtocol?

    // MARK: Presenting

    static func present(in browser: BrowserViewController, mode: Mode? = nil) {
        let library = LibraryViewController(mode: mode ?? Mode(rawValue: UserDefaults.standard.integer(forKey: modeKey)) ?? .bookmarks)
        library.browser = browser
        let navigation = UINavigationController(rootViewController: library)
        navigation.navigationBar.prefersLargeTitles = true
        navigation.view.tintColor = Design.accent
        LibraryViewController.style(navigation, in: browser)
        browser.presentOnTop(navigation)
    }

    /// iPhone: a sheet that opens half height (Safari); iPad and other tablet-sized windows
    /// (the iPhone Duo's inner display, either way up): a form sheet.
    static func style(_ navigation: UINavigationController, in browser: UIViewController, large: Bool = false) {
        let size = browser.view.window?.bounds.size ?? browser.view.bounds.size
        if browser.traitCollection.horizontalSizeClass == .regular || min(size.width, size.height) >= 600 {
            navigation.modalPresentationStyle = .formSheet
            navigation.preferredContentSize = CGSize(width: 540, height: 720)
        } else {
            navigation.modalPresentationStyle = .pageSheet
            if let sheet = navigation.sheetPresentationController {
                sheet.detents = large ? [.large()] : [.medium(), .large()]
                sheet.prefersGrabberVisible = !large
                sheet.prefersScrollingExpandsWhenScrolledToEdge = true
                sheet.prefersEdgeAttachedInCompactHeight = true
                sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = true
            }
        }
    }

    init(mode: Mode, folder: BookmarkStore.Node? = nil) {
        self.mode = folder != nil ? .bookmarks : mode
        self.folder = folder
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        tableView.frame = view.bounds
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(LibraryCell.self, forCellReuseIdentifier: LibraryCell.reuseID)
        tableView.allowsSelectionDuringEditing = true
        tableView.keyboardDismissMode = .onDrag
        tableView.accessibilityIdentifier = "libraryTable"
        view.addSubview(tableView)

        if folder == nil {
            for item in Mode.allCases {
                let image = Design.symbol(item.symbol, size: 15, weight: .medium)
                image?.accessibilityLabel = item.title
                segments.insertSegment(with: image, at: item.rawValue, animated: false)
            }
            segments.selectedSegmentIndex = mode.rawValue
            segments.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)
            segments.accessibilityIdentifier = "librarySegments"
            segments.widthAnchor.constraint(equalToConstant: 220).isActive = true
            navigationItem.titleView = segments
            navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.autocapitalizationType = .none
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        navigationItem.largeTitleDisplayMode = .always
        definesPresentationContext = true

        dataObserver = NotificationCenter.default.addObserver(forName: DataSources.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dataChanged() }
        }
        applyMode()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(false, animated: animated)
        reload()
    }

    deinit {
        if let dataObserver { NotificationCenter.default.removeObserver(dataObserver) }
    }

    @objc private func segmentChanged() {
        guard let next = Mode(rawValue: segments.selectedSegmentIndex) else { return }
        setEditing(false, animated: false)
        mode = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.modeKey)
        applyMode()
    }

    private func applyMode() {
        title = folder?.title ?? mode.title
        searchController.searchBar.placeholder = "Search \(folder?.title ?? mode.title)"
        searchController.searchBar.text = ""
        searchText = ""
        updateToolbar()
        reload()
        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
    }

    /// Changes from elsewhere (another window, the page menu); history has no
    /// notification of its own, it is re-read when shown.
    private func dataChanged() {
        guard !tableView.isEditing || mode != .bookmarks else { return }
        // History: re-read only while one page is shown (a reload would drop later pages).
        if mode != .history || historyCount < Self.historyPage { reload() }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard text != searchText else { return }
        searchText = text
        reload()
    }

    // MARK: Toolbar

    private func updateToolbar() {
        let flexible = UIBarButtonItem.flexibleSpace()
        var items: [UIBarButtonItem] = []
        switch mode {
        case .bookmarks:
            if tableView.isEditing {
                items = [UIBarButtonItem(title: "New Folder", primaryAction: UIAction { [weak self] _ in self?.newFolder() }), flexible,
                         doneEditingItem()]
            } else {
                let more = UIBarButtonItem(image: Design.symbol("ellipsis.circle"), menu: UIMenu(children: [
                    UIAction(title: "Import Bookmarks…", image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                        guard let self else { return }
                        BookmarkFiles.importBookmarks(from: self)
                    },
                    UIAction(title: "Export Bookmarks…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                        guard let self else { return }
                        BookmarkFiles.exportBookmarks(from: self)
                    },
                ]))
                more.accessibilityLabel = "More"
                items = folder == nil ? [more, flexible, editItem()] : [flexible, editItem()]
            }
        case .readingList:
            if tableView.isEditing {
                items = [UIBarButtonItem(title: "Clear Read", primaryAction: UIAction { [weak self] _ in
                    ReadingList.shared.removeAll(read: true)
                    self?.reload()
                }), flexible, doneEditingItem()]
            } else {
                let toggle = UIBarButtonItem(title: showUnreadOnly ? "Show All" : "Show Unread", primaryAction: UIAction { [weak self] _ in
                    guard let self else { return }
                    self.showUnreadOnly.toggle()
                    self.updateToolbar()
                    self.reload()
                })
                items = [toggle, flexible, editItem()]
            }
        case .history:
            let clear = UIBarButtonItem(title: "Clear", primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                ClearHistoryViewController.present(from: self, browser: self.browser) { [weak self] in self?.reload() }
            })
            clear.tintColor = .systemRed
            clear.accessibilityIdentifier = "clearHistory"
            items = [clear, flexible]
        }
        setToolbarItems(items, animated: false)
    }

    private func editItem() -> UIBarButtonItem {
        UIBarButtonItem(title: "Edit", primaryAction: UIAction { [weak self] _ in self?.setEditing(true, animated: true) })
    }

    private func doneEditingItem() -> UIBarButtonItem {
        let item = UIBarButtonItem(title: "Done", primaryAction: UIAction { [weak self] _ in self?.setEditing(false, animated: true) })
        item.style = .done
        return item
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        tableView.setEditing(editing, animated: animated)
        // One "Done" at a time: the toolbar's ends editing, the sheet's comes back after.
        if folder == nil { navigationItem.rightBarButtonItem?.isHidden = editing }
        segments.isEnabled = !editing
        updateToolbar()
        if !editing { reload() }
    }

    // MARK: Data

    func reload() {
        guard isViewLoaded else { return }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        switch mode {
        case .bookmarks:
            if query.isEmpty {
                bookmarkRows = (folder ?? BookmarkStore.shared.root).children ?? []
            } else {
                bookmarkRows = BookmarkStore.shared.search(query)
            }
            tableView.reloadData()
        case .readingList:
            var items = ReadingList.shared.sortedItems
            if showUnreadOnly { items = items.filter { !$0.read } }
            if !query.isEmpty {
                let needle = query.lowercased()
                items = items.filter { $0.title.lowercased().contains(needle) || URLText.display($0.url).lowercased().contains(needle) }
            }
            readingRows = items
            tableView.reloadData()
        case .history:
            historyGeneration += 1
            historySections = []
            historyCount = 0
            historyComplete = false
            historyLoading = false
            tableView.reloadData()
            loadMoreHistory()
        }
        setNeedsUpdateContentUnavailableConfiguration()
    }

    private func loadMoreHistory() {
        guard !historyLoading, !historyComplete else { return }
        historyLoading = true
        let generation = historyGeneration
        let offset = historyCount
        HistoryStore.shared.list(query: searchText.trimmingCharacters(in: .whitespaces), limit: Self.historyPage, offset: offset) { entries in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, generation == self.historyGeneration else { return }
                    self.historyLoading = false
                    self.historyComplete = entries.count < Self.historyPage
                    self.historyCount += entries.count
                    self.appendHistory(entries)
                    self.tableView.reloadData()
                    self.setNeedsUpdateContentUnavailableConfiguration()
                }
            }
        }
    }

    private func appendHistory(_ entries: [HistoryStore.Entry]) {
        for entry in entries {
            let title = Self.dayTitle(entry.lastVisit)
            if historySections.last?.title == title { historySections[historySections.count - 1].entries.append(entry) }
            else { historySections.append((title, [entry])) }
        }
    }

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEE d MMMM")
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()

    static func dayTitle(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return weekdayFormatter.string(from: date)
    }

    // MARK: Empty state

    override func updateContentUnavailableConfiguration(using state: UIContentUnavailableConfigurationState) {
        let empty: Bool
        switch mode {
        case .bookmarks: empty = bookmarkRows.isEmpty
        case .readingList: empty = readingRows.isEmpty
        case .history: empty = historySections.isEmpty && !historyLoading
        }
        guard empty else { contentUnavailableConfiguration = nil; return }
        if !searchText.isEmpty {
            contentUnavailableConfiguration = UIContentUnavailableConfiguration.search()
            return
        }
        var config = UIContentUnavailableConfiguration.empty()
        config.image = Design.symbol(mode.symbol, size: 40, weight: .light)
        config.imageProperties.tintColor = Design.textTertiary
        switch mode {
        case .bookmarks:
            config.text = folder == nil ? "No Bookmarks" : "This Folder Is Empty"
            config.secondaryText = "Bookmark pages from the page menu to find them here."
        case .readingList:
            config.text = showUnreadOnly ? "No Unread Pages" : "Reading List Is Empty"
            config.secondaryText = "Pages you add to your Reading List appear here, ready to read later."
        case .history:
            config.text = "No History"
            config.secondaryText = "Websites you visit appear here. Private tabs are never recorded."
        }
        config.textProperties.font = Design.font(.title3, weight: .semibold)
        contentUnavailableConfiguration = config
    }

    // MARK: Table

    func numberOfSections(in tableView: UITableView) -> Int {
        mode == .history ? historySections.count : 1
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch mode {
        case .bookmarks: bookmarkRows.count
        case .readingList: readingRows.count
        case .history: historySections[section].entries.count
        }
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        mode == .history ? historySections[section].title : nil
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: LibraryCell.reuseID, for: indexPath) as! LibraryCell
        switch mode {
        case .bookmarks:
            let node = bookmarkRows[indexPath.row]
            if node.isFolder {
                cell.configureFolder(title: node.title, count: node.bookmarkCount,
                                     symbol: BookmarkStore.shared.isFavorites(node) ? "star" : "folder")
            } else {
                cell.configure(title: node.title, subtitle: node.url.map(URLText.host), url: node.url)
            }
        case .readingList:
            let item = readingRows[indexPath.row]
            cell.configure(title: item.title, subtitle: URLText.host(item.url), url: item.url, titleLines: 2, unread: !item.read)
        case .history:
            let entry = historySections[indexPath.section].entries[indexPath.row]
            let host = URLText.host(entry.url)
            cell.configure(title: entry.title.isEmpty ? URLText.display(entry.url) : entry.title,
                           subtitle: "\(host) · \(Self.timeFormatter.string(from: entry.lastVisit))", url: entry.url)
        }
        return cell
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if mode == .history, indexPath.section == historySections.count - 1,
           indexPath.row >= historySections[indexPath.section].entries.count - 20 {
            loadMoreHistory()
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch mode {
        case .bookmarks:
            let node = bookmarkRows[indexPath.row]
            if tableView.isEditing {
                if !BookmarkStore.shared.isFavorites(node) { edit(node) }
            } else if node.isFolder {
                let child = LibraryViewController(mode: .bookmarks, folder: node)
                child.browser = browser
                navigationController?.pushViewController(child, animated: true)
            } else if let url = node.url {
                open(url)
            }
        case .readingList:
            guard !tableView.isEditing else { return }
            let item = readingRows[indexPath.row]
            ReadingList.shared.setRead(item.id, true)
            open(item.url)
        case .history:
            open(historySections[indexPath.section].entries[indexPath.row].url)
        }
    }

    // Reordering (bookmarks in a folder, not while searching).

    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        mode == .bookmarks && searchText.isEmpty && !BookmarkStore.shared.isFavorites(bookmarkRows[indexPath.row])
    }

    func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath,
                   toProposedIndexPath proposed: IndexPath) -> IndexPath {
        // Favorites stays first in the root folder.
        if folder == nil, proposed.row == 0, BookmarkStore.shared.isFavorites(bookmarkRows[0]) { return IndexPath(row: 1, section: 0) }
        return proposed
    }

    func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        let node = bookmarkRows[source.row]
        let target = folder ?? BookmarkStore.shared.root
        // `move` takes the index before removal: moving down means one past the target row.
        BookmarkStore.shared.move(node, to: target, index: destination.row > source.row ? destination.row + 1 : destination.row)
        bookmarkRows = target.children ?? []
    }

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        !(mode == .bookmarks && BookmarkStore.shared.isFavorites(bookmarkRows[indexPath.row]))
    }

    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        if editingStyle == .delete { delete(at: indexPath) }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard self.tableView(tableView, canEditRowAt: indexPath) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            self?.delete(at: indexPath)
            done(true)
        }
        delete.image = UIImage(systemName: "trash")
        var actions = [delete]
        if mode == .bookmarks {
            let node = bookmarkRows[indexPath.row]
            let edit = UIContextualAction(style: .normal, title: "Edit") { [weak self] _, _, done in
                self?.edit(node)
                done(true)
            }
            edit.image = UIImage(systemName: "pencil")
            edit.backgroundColor = Design.rgb(0x5B6B8C)
            actions.append(edit)
        }
        return UISwipeActionsConfiguration(actions: actions)
    }

    func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard mode == .readingList else { return nil }
        let item = readingRows[indexPath.row]
        let action = UIContextualAction(style: .normal, title: item.read ? "Mark Unread" : "Mark Read") { [weak self] _, _, done in
            ReadingList.shared.setRead(item.id, !item.read)
            self?.reload()
            done(true)
        }
        action.image = UIImage(systemName: item.read ? "circle.fill" : "circle")
        action.backgroundColor = Design.accent
        return UISwipeActionsConfiguration(actions: [action])
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let url: URL?
        var extra: [UIMenuElement] = []
        switch mode {
        case .bookmarks:
            let node = bookmarkRows[indexPath.row]
            url = node.url
            if !BookmarkStore.shared.isFavorites(node) {
                extra.append(UIAction(title: node.isFolder ? "Rename" : "Edit", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.edit(node) })
            }
            if node.isFolder {
                let urls = (node.children ?? []).compactMap(\.url)
                if !urls.isEmpty {
                    extra.insert(UIAction(title: "Open in New Tabs", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                        guard let self, let store = self.browser?.store else { return }
                        for url in urls { store.open(url, isPrivate: store.isPrivate, select: false) }
                        if let last = store.visibleTabs.last { store.select(last) }
                        self.dismiss(animated: true)
                    }, at: 0)
                }
            }
        case .readingList:
            let item = readingRows[indexPath.row]
            url = item.url
            extra.append(UIAction(title: item.read ? "Mark as Unread" : "Mark as Read", image: UIImage(systemName: item.read ? "circle.fill" : "circle")) { [weak self] _ in
                ReadingList.shared.setRead(item.id, !item.read)
                self?.reload()
            })
        case .history:
            url = historySections[indexPath.section].entries[indexPath.row].url
        }
        let canDelete = self.tableView(tableView, canEditRowAt: indexPath)
        return UIContextMenuConfiguration(identifier: indexPath as NSIndexPath, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var groups: [UIMenuElement] = []
            if let url {
                groups.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in self?.open(url, newTab: true) },
                    UIAction(title: "Open in New Private Tab", image: UIImage(systemName: "hand.raised")) { [weak self] _ in self?.open(url, newTab: true, isPrivate: true) },
                ]))
                groups.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.url = url },
                    UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.share(url, at: indexPath) },
                ]))
            }
            if !extra.isEmpty { groups.append(UIMenu(options: .displayInline, children: extra)) }
            if canDelete {
                groups.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    self?.delete(at: indexPath)
                })
            }
            return UIMenu(children: groups)
        }
    }

    // MARK: Actions

    func open(_ url: URL, newTab: Bool = false, isPrivate: Bool? = nil) {
        guard let browser else { return }
        if newTab {
            browser.store.open(url, isPrivate: isPrivate ?? browser.store.isPrivate)
        } else {
            browser.navigate(url.absoluteString)
        }
        dismiss(animated: true)
    }

    private func share(_ url: URL, at indexPath: IndexPath) {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath) ?? tableView
        present(controller, animated: true)
    }

    private func delete(at indexPath: IndexPath) {
        switch mode {
        case .bookmarks:
            let node = bookmarkRows[indexPath.row]
            BookmarkStore.shared.remove(node)
            bookmarkRows.remove(at: indexPath.row)
            tableView.deleteRows(at: [indexPath], with: .automatic)
        case .readingList:
            ReadingList.shared.remove(readingRows[indexPath.row].id)
            readingRows.remove(at: indexPath.row)
            tableView.deleteRows(at: [indexPath], with: .automatic)
        case .history:
            let entry = historySections[indexPath.section].entries.remove(at: indexPath.row)
            HistoryStore.shared.delete(url: entry.url)
            historyCount -= 1
            if historySections[indexPath.section].entries.isEmpty {
                historySections.remove(at: indexPath.section)
                tableView.deleteSections([indexPath.section], with: .automatic)
            } else {
                tableView.deleteRows(at: [indexPath], with: .automatic)
            }
        }
        setNeedsUpdateContentUnavailableConfiguration()
    }

    private func edit(_ node: BookmarkStore.Node) {
        let editor = BookmarkEditViewController(editing: node)
        editor.onSave = { [weak self] in self?.reload() }
        present(BookmarkEditViewController.wrap(editor), animated: true)
    }

    private func newFolder() {
        let editor = BookmarkEditViewController(newFolderIn: folder ?? BookmarkStore.shared.root)
        editor.onSave = { [weak self] in self?.reload() }
        present(BookmarkEditViewController.wrap(editor), animated: true)
    }
}
