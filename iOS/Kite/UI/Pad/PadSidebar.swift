import UIKit

/// Safari's iPad sidebar: tab groups (Private, the ungrouped tabs, each group; a speaker
/// on a list whose tab plays audio; touch and hold to rename or delete; the header's +
/// makes a group), then Bookmarks, Reading List and
/// History (expandable, with the first items inline; the full lists open the library),
/// Downloads and Settings. A floating glass panel; `PadChrome` decides whether it
/// pushes the page aside (wide windows) or floats over it (narrow ones).
@MainActor
final class PadSidebar: UIViewController, UICollectionViewDelegate {
    static let width: CGFloat = 320

    enum Item: Hashable {
        case tabs, privateTabs
        case group(UUID)
        case bookmarks, readingList, history
        case site(SiteItem, Section)
        case showAll(Section)
        case downloads, settings
    }

    enum Section: Int, Hashable { case groups, bookmarks, readingList, history, more }

    unowned let browser: BrowserViewController
    var onClose: (() -> Void)?
    /// The sidebar floats over the page (narrow window): picking something closes it.
    var isOverlay = false

    private let panel = Design.glassView(cornerRadius: 26)
    private let header = UIView()
    private let closeButton = UIButton(type: .system)
    private let newGroupButton = UIButton(type: .system)
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var expanded: Set<Item> = [.bookmarks]
    private var storeObserver: UUID?
    /// The store observed (weak: the browser, and with it the store, can go first when its
    /// window closes).
    private weak var observedStore: TabStore?

    deinit {
        if let storeObserver { MainActor.assumeIsolated { observedStore?.removeObserver(storeObserver) } }
    }

    init(browser: BrowserViewController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.12
        view.layer.shadowRadius = 20
        view.layer.shadowOffset = CGSize(width: 0, height: 6)
        view.addSubview(panel)
        view.accessibilityIdentifier = "sidebar"

        // Safari: the sidebar's own button at its top right, nothing else in the header.
        closeButton.setImage(Design.symbol("sidebar.left", size: 18, weight: .medium), for: .normal)
        closeButton.tintColor = Design.textPrimary
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.accessibilityLabel = "Hide Sidebar"
        closeButton.accessibilityIdentifier = "hideSidebarButton"
        closeButton.isPointerInteractionEnabled = true
        closeButton.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .highlight(UITargetedPreview(view: button)), shape: .roundedRect(button.frame, radius: button.bounds.height / 2))
        }
        header.addSubview(closeButton)
        newGroupButton.setImage(Design.symbol("plus.square.on.square", size: 17, weight: .medium), for: .normal)
        newGroupButton.tintColor = Design.textPrimary
        newGroupButton.accessibilityLabel = "New Tab Group"
        newGroupButton.accessibilityIdentifier = "sidebarNewGroup"
        newGroupButton.showsMenuAsPrimaryAction = true
        newGroupButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            // Only the "new group" entries of the switcher (the list is right below).
            completion(Array(TabGroupNames.switcherElements(in: self.browser, openIfEmpty: true).dropFirst()))
        }])
        newGroupButton.isPointerInteractionEnabled = true
        newGroupButton.pointerStyleProvider = closeButton.pointerStyleProvider
        header.addSubview(newGroupButton)
        panel.contentView.addSubview(header)

        var configuration = UICollectionLayoutListConfiguration(appearance: .sidebar)
        configuration.backgroundColor = .clear
        configuration.showsSeparators = false
        configuration.headerMode = .none
        let layout = UICollectionViewCompositionalLayout { _, environment in
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            section.contentInsets.bottom = 14
            section.contentInsetsReference = .layoutMargins
            return section
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        // The sidebar sits under the page's bars, whose inset is the browser's safe area:
        // it is not this list's (the first row grew by it).
        collectionView.insetsLayoutMarginsFromSafeArea = false
        collectionView.contentInset.bottom = 12
        collectionView.delegate = self
        collectionView.accessibilityIdentifier = "sidebarList"
        panel.contentView.addSubview(collectionView)

        let row = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            cell.insetsLayoutMarginsFromSafeArea = false
            self?.configure(cell, item)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, item in
            view.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
        }
        // A tab starting or stopping audio: the speaker on its list.
        observedStore = browser.store
        storeObserver = browser.store.observe { [weak self] event in
            if case .tab(_, .audio) = event { self?.refreshGroups() }
        }
        dataSource.sectionSnapshotHandlers.willExpandItem = { [weak self] item in self?.expanded.insert(item) }
        dataSource.sectionSnapshotHandlers.willCollapseItem = { [weak self] item in self?.expanded.remove(item) }
        reload()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        panel.frame = view.bounds
        view.layer.shadowPath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 26).cgPath
        // The header keeps the window controls' corner (iPadOS 26 windows) free.
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 56)
        closeButton.frame = CGRect(x: view.bounds.width - 8 - 44, y: 8, width: 44, height: 44)
        newGroupButton.frame = CGRect(x: closeButton.frame.minX - 44, y: 8, width: 44, height: 44)
        collectionView.frame = CGRect(x: 0, y: header.frame.maxY, width: view.bounds.width,
                                      height: view.bounds.height - header.frame.maxY)
    }

    /// The window controls' room in `view`'s top-left corner (iPadOS 26 windows).
    static func windowControlsInset(of view: UIView) -> (top: CGFloat, left: CGFloat) {
        guard #available(iOS 26.0, *), let window = view.window else { return (0, 0) }
        let insets = window.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        let origin = view.convert(CGPoint.zero, to: window)
        return (0, max(0, insets.left - origin.x))
    }

    // MARK: Content

    /// Rebuilds the lists (on open: tab counts, bookmarks, reading list may have changed).
    func reload() {
        guard isViewLoaded else { return }
        applyGroups(animated: false)

        for (section, item, sites) in [(Section.bookmarks, Item.bookmarks, DataSources.favorites()),
                                       (.readingList, .readingList, DataSources.readingList()),
                                       (.history, .history, DataSources.frequentlyVisited())] {
            var snapshot = NSDiffableDataSourceSectionSnapshot<Item>()
            snapshot.append([item])
            var seen: Set<URL> = []
            let unique = sites.filter { seen.insert($0.url).inserted }.prefix(8)
            snapshot.append(unique.map { .site($0, section) } + [.showAll(section)], to: item)
            if expanded.contains(item) { snapshot.expand([item]) }
            dataSource.apply(snapshot, to: section, animatingDifferences: false)
        }
        var more = NSDiffableDataSourceSectionSnapshot<Item>()
        more.append([.downloads, .settings])
        dataSource.apply(more, to: .more, animatingDifferences: false)
        refreshGroups()
    }

    /// Private, the ungrouped tabs, then each group (Safari's order).
    private func applyGroups(animated: Bool) {
        var groups = NSDiffableDataSourceSectionSnapshot<Item>()
        groups.append([.privateTabs, .tabs] + browser.store.groups.map { .group($0.id) })
        dataSource.apply(groups, to: .groups, animatingDifferences: animated)
    }

    /// Tab counts, the groups, and which list is on screen.
    func refreshGroups() {
        guard isViewLoaded else { return }
        let items = dataSource.snapshot(for: .groups).items
        let wanted = [Item.privateTabs, .tabs] + browser.store.groups.map { .group($0.id) }
        if items != wanted { applyGroups(animated: view.window != nil) }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(wanted.filter { snapshot.indexOfItem($0) != nil })
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func configure(_ cell: UICollectionViewListCell, _ item: Item) {
        let store = browser.store
        var content = UIListContentConfiguration.sidebarCell()
        var accessories: [UICellAccessory] = []
        var isCurrent = false
        switch item {
        case .tabs:
            content.text = TabGroupNames.ungroupedTitle(store)
            content.image = UIImage(systemName: "square.on.square")
            isCurrent = !store.isPrivate && store.currentGroupID == nil
            accessories += Self.audioAccessory(store.tabs(inGroup: nil))
        case .privateTabs:
            content.text = "Private"
            content.image = UIImage(systemName: "hand.raised")
            accessories += Self.audioAccessory(store.privateTabs)
            if !store.privateTabs.isEmpty { accessories.append(.label(text: "\(store.privateTabs.count)")) }
            isCurrent = store.isPrivate
        case .group(let id):
            content.text = store.group(id: id)?.title
            content.image = UIImage(systemName: "square.stack")
            let tabs = store.tabs(inGroup: id)
            accessories += Self.audioAccessory(tabs)
            accessories.append(.label(text: "\(tabs.count)"))
            isCurrent = !store.isPrivate && store.currentGroupID == id
        case .bookmarks, .readingList, .history:
            content = UIListContentConfiguration.sidebarHeader()
            content.text = item == .bookmarks ? "Bookmarks" : item == .readingList ? "Reading List" : "History"
            content.image = UIImage(systemName: item == .bookmarks ? "book" : item == .readingList ? "eyeglasses" : "clock")
            content.textProperties.font = Design.font(.body, weight: .semibold)
            content.textProperties.color = Design.textPrimary
            accessories.append(.outlineDisclosure(options: .init(style: .cell)))
        case .site(let site, _):
            content.text = site.title.isEmpty ? (site.url.host ?? site.url.absoluteString) : site.title
            content.image = TabIcons.icon(url: site.url, title: site.title, size: 18)
            content.imageProperties.maximumSize = CGSize(width: 18, height: 18)
            content.imageProperties.cornerRadius = 4
            content.textProperties.numberOfLines = 1
        case .showAll(let section):
            content.text = section == .bookmarks ? "All Bookmarks" : section == .readingList ? "All Reading List" : "All History"
            content.textProperties.color = Design.accent
            content.image = UIImage(systemName: "ellipsis.circle")
        case .downloads:
            content.text = "Downloads"
            content.image = UIImage(systemName: "arrow.down.circle")
        case .settings:
            content.text = "Settings"
            content.image = UIImage(systemName: "gearshape")
        }
        // One icon column, whatever the symbol's width (the glasses are wider than the clock).
        if case .site = item {} else { content.imageProperties.reservedLayoutSize = CGSize(width: 28, height: 0) }
        content.imageProperties.tintColor = isCurrent ? (store.isPrivate ? Design.privateAccent : Design.accent) : nil
        cell.contentConfiguration = content
        for view in [cell.contentView] + cell.contentView.subviews { view.insetsLayoutMarginsFromSafeArea = false }
        cell.accessories = accessories
        var background = UIBackgroundConfiguration.listSidebarCell()
        background.cornerRadius = 12
        if isCurrent { background.backgroundColor = Design.fieldFill }
        cell.backgroundConfiguration = background
        cell.accessibilityTraits = isCurrent ? [.button, .selected] : .button
    }

    /// A speaker when a tab of the list plays audio (muted: none; the tab shows it).
    private static func audioAccessory(_ tabs: [Tab]) -> [UICellAccessory] {
        guard tabs.contains(where: { $0.isAudible && !$0.isMuted }) else { return [] }
        let image = UIImageView(image: Design.symbol("speaker.wave.2.fill", size: 12, weight: .semibold))
        image.tintColor = Design.textSecondary
        image.accessibilityLabel = "Playing audio"
        return [.customView(configuration: .init(customView: image, placement: .trailing(displayed: .always)))]
    }

    // MARK: Actions

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        let store = browser.store
        switch item {
        case .tabs:
            store.showGroup(nil, openIfEmpty: true)
            refreshGroups()
        case .group(let id):
            store.showGroup(id, openIfEmpty: true)
            refreshGroups()
        case .privateTabs:
            if store.privateTabs.isEmpty { store.open(nil, isPrivate: true) } else { store.setPrivate(true) }
            refreshGroups()
        case .bookmarks, .readingList, .history:
            var snapshot = dataSource.snapshot(for: indexPath.section == Section.bookmarks.rawValue ? .bookmarks
                                               : indexPath.section == Section.readingList.rawValue ? .readingList : .history)
            if snapshot.isExpanded(item) { snapshot.collapse([item]); expanded.remove(item) } else { snapshot.expand([item]); expanded.insert(item) }
            dataSource.apply(snapshot, to: Section(rawValue: indexPath.section)!, animatingDifferences: true)
            return
        case .site(let site, _):
            browser.navigate(site.url.absoluteString)
        case .showAll:
            Panels.showLibrary(browser)
        case .downloads:
            Panels.showDownloads(browser)
        case .settings:
            Panels.showSettings(browser)
        }
        if isOverlay { onClose?() }
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let item = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let browser = self.browser
        if case .group(let id) = item, let group = browser.store.group(id: id) {
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(children: [
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in
                        TabGroupNames.ask(title: "Rename Tab Group", initial: group.title, in: browser) { name in
                            browser.store.renameGroup(id, to: name)
                        }
                    },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                        TabGroupNames.confirmDelete(group, in: browser, sourceView: nil)
                    },
                ])
            }
        }
        guard case .site(let site, _) = item else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            var actions: [UIMenuElement] = [
                UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in browser.store.open(site.url) },
            ]
            if UIApplication.shared.supportsMultipleScenes {
                actions.append(UIAction(title: "Open in New Window", image: UIImage(systemName: "macwindow.badge.plus")) { _ in
                    browser.openInNewWindow(url: site.url)
                })
            }
            actions.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = site.url })
            return UIMenu(children: actions)
        }
    }

    @objc private func closeTapped() { onClose?() }
}
