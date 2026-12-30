import UIKit

/// All tabs as a grid of cards (Safari's tab overview), for both chromes: the page zooms
/// into its card on the way in and out of the card picked; cards close with their ✕ or a
/// sideways swipe, reorder by drag. At the top, Safari 26's two glass buttons: search
/// (it opens into the field that filters the cards) and a menu (close all, reopen, arrange
/// by title or website), with the cards scrolling under them. The bottom toolbar has
/// + (new tab), the Private / Tabs switch (the private side is dark) and Done. Full screen
/// on iPad too, with more columns.
///
/// Pinned tabs come first as a row of compact tiles. The Tabs side of the switch names the
/// group on screen; tapping it when selected opens the tab group menu (Safari's title menu).
/// Search covers every group, results grouped under their group's name.
@MainActor
final class TabOverviewController: UIViewController, UICollectionViewDelegate, UICollectionViewDragDelegate,
    UICollectionViewDropDelegate, UIViewControllerTransitioningDelegate, UITextFieldDelegate {
    unowned let browser: BrowserViewController
    private let store: TabStore
    private let background = UIView()
    private var collection: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<OverviewSection, OverviewItem>!
    /// Over the Tabs segment while it is selected: opens the tab group menu.
    private let groupMenuButton = UIButton(type: .custom)
    private let groupChevron = UIImageView(image: Design.symbol("chevron.down", size: 10, weight: .bold))
    /// The list shown last (a change crossfades the cards).
    private var shownList: (isPrivate: Bool, group: UUID?) = (false, nil)
    private let toolbar = PassthroughEffectView.glassContainer(spacing: 6)
    private let newTabButton = KiteGlassButton(symbol: "plus", label: "New Tab", size: 20, weight: .medium)
    private let doneButton = KiteGlassButton(symbol: "checkmark", label: "Done", size: 19, weight: .semibold)
    private let modeGlass = KiteGlassView(interactive: false)
    private let modeControl = UISegmentedControl(items: ["Private", "Tabs"])
    private let emptyView = TabOverviewEmptyView()
    private let topBar = PassthroughEffectView.glassContainer(spacing: 8)
    private let searchGlass = KiteGlassView(interactive: true)
    private let searchIcon = UIImageView(image: Design.symbol("magnifyingglass", size: 17, weight: .medium))
    private let searchField = UISearchTextField()
    private let moreButton = KiteGlassButton(symbol: "ellipsis", label: "More", size: 17, weight: .semibold)
    private var searching = false
    private var filter = ""
    private var storeObserver: UUID?
    /// The card hidden while the zoom transition draws it.
    private var hiddenCard: UUID?

    init(browser: BrowserViewController) {
        self.browser = browser
        self.store = browser.store
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        transitioningDelegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let storeObserver { MainActor.assumeIsolated { store.removeObserver(storeObserver) } }
    }

    /// `Panels.showTabOverview`.
    static func present(from browser: BrowserViewController) {
        guard browser.presentedViewController == nil else { return }
        browser.view.endEditing(true)
        if let tab = browser.store.selected { TabSnapshots.capture(tab) }
        browser.present(TabOverviewController(browser: browser), animated: true)
    }

    /// The swipe up on the iPhone bar: the overview comes in following the finger
    /// (`update` / `end` on the returned transition).
    static func presentInteractively(from browser: BrowserViewController) -> TabOverviewTransition? {
        guard browser.presentedViewController == nil else { return nil }
        browser.view.endEditing(true)
        if let tab = browser.store.selected { TabSnapshots.capture(tab) }
        let overview = TabOverviewController(browser: browser)
        let transition = TabOverviewTransition(presenting: true, interactive: true)
        overview.interactivePresentation = transition
        browser.present(overview, animated: true)
        return transition
    }

    /// Handed to UIKit once, for the presentation that follows a finger.
    private var interactivePresentation: TabOverviewTransition?

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "tabOverview"
        view.addSubview(background)

        collection = UICollectionView(frame: view.bounds, collectionViewLayout: makeLayout())
        collection.backgroundColor = .clear
        collection.delegate = self
        collection.dragDelegate = self
        collection.dropDelegate = self
        collection.dragInteractionEnabled = true
        collection.alwaysBounceVertical = true
        collection.keyboardDismissMode = .onDrag
        collection.contentInsetAdjustmentBehavior = .always
        collection.accessibilityIdentifier = "tabGrid"
        collection.register(TabOverviewCell.self, forCellWithReuseIdentifier: "tab")
        collection.register(TabOverviewPinnedCell.self, forCellWithReuseIdentifier: "pinned")
        collection.register(TabOverviewSectionHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                            withReuseIdentifier: "header")
        view.addSubview(collection)

        dataSource = UICollectionViewDiffableDataSource<OverviewSection, OverviewItem>(collectionView: collection) { [weak self] collection, indexPath, item in
            let id = item.id
            if item.tile {
                let cell = collection.dequeueReusableCell(withReuseIdentifier: "pinned", for: indexPath) as! TabOverviewPinnedCell
                guard let self, let tab = self.store.tab(id: id) else { return cell }
                cell.configure(tab: tab, isCurrent: tab === self.store.selected, accent: self.accent)
                return cell
            }
            let cell = collection.dequeueReusableCell(withReuseIdentifier: "tab", for: indexPath) as! TabOverviewCell
            guard let self, let tab = self.store.tab(id: id) else { return cell }
            self.configure(cell, tab: tab)
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] collection, kind, indexPath in
            let header = collection.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "header", for: indexPath) as! TabOverviewSectionHeader
            if let self, case .results(let id)? = self.dataSource.sectionIdentifier(for: indexPath.section) {
                header.label.text = self.store.isPrivate ? "Private" : TabGroupNames.title(of: id, in: self.store)
            }
            return header
        }
        view.addSubview(emptyView)
        buildTopBar()
        view.addSubview(toolbar)
        toolbar.contentView.addSubview(newTabButton)
        toolbar.contentView.addSubview(modeGlass)
        toolbar.contentView.addSubview(doneButton)
        modeGlass.contentView.addSubview(modeControl)
        newTabButton.button.accessibilityIdentifier = "overviewNewTab"
        newTabButton.button.addAction(UIAction { [weak self] _ in self?.newTab() }, for: .primaryActionTriggered)
        newTabButton.button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            let store = self.store
            var items: [UIMenuElement] = []
            if !RecentlyClosed.shared.entries(for: store).isEmpty {
                items.append(UIAction(title: "Reopen Last Closed Tab", image: UIImage(systemName: "arrow.uturn.backward")) { _ in
                    store.reopenClosedTab()
                })
            }
            completion(items)
        }])
        doneButton.button.accessibilityIdentifier = "overviewDone"
        doneButton.button.addAction(UIAction { [weak self] _ in self?.done() }, for: .primaryActionTriggered)
        modeControl.accessibilityIdentifier = "privateSwitch"
        modeControl.addAction(UIAction { [weak self] _ in self?.modeChanged() }, for: .valueChanged)
        modeControl.selectedSegmentIndex = store.isPrivate ? 0 : 1
        groupMenuButton.accessibilityIdentifier = "groupSwitcher"
        groupMenuButton.showsMenuAsPrimaryAction = true
        groupMenuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            completion(TabGroupNames.switcherElements(in: self.browser, openIfEmpty: false))
        }])
        modeGlass.contentView.addSubview(groupMenuButton)
        groupChevron.isUserInteractionEnabled = false
        modeGlass.contentView.addSubview(groupChevron)
        shownList = (store.isPrivate, store.currentGroupID)

        storeObserver = store.observe { [weak self] event in self?.storeChanged(event) }
        applyLook()
        applySnapshot(animated: false)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { store.isPrivate ? .lightContent : .default }

    private var accent: UIColor { store.isPrivate ? Design.privateAccent : Design.accent }

    private func applyLook() {
        let isPrivate = store.isPrivate
        view.overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        background.backgroundColor = isPrivate ? Design.privateChrome : Design.dynamic(Design.rgb(0xEEF0F5), Design.rgb(0x101116))
        view.tintColor = accent
        let tint: UIColor? = isPrivate ? Design.privateChrome.withAlphaComponent(0.7) : nil
        for glass in [newTabButton.glass, modeGlass, searchGlass, moreButton.glass] { glass.tint = tint }
        // Done is the accent's (Safari's blue check).
        doneButton.glass.tint = accent
        doneButton.button.tintColor = Design.onAccent
        modeControl.selectedSegmentIndex = isPrivate ? 0 : 1
        modeControl.selectedSegmentTintColor = isPrivate ? Design.privateAccent : nil
        modeControl.setTitleTextAttributes([.foregroundColor: UIColor.white, .font: Design.font(.subheadline, weight: .semibold)], for: .selected)
        if !isPrivate {
            modeControl.setTitleTextAttributes([.foregroundColor: Design.textPrimary, .font: Design.font(.subheadline, weight: .semibold)], for: .selected)
        }
        modeControl.setTitleTextAttributes([.foregroundColor: Design.textSecondary, .font: Design.font(.subheadline, weight: .medium)], for: .normal)
        groupChevron.tintColor = Design.textPrimary
        updateModeTitles()
        setNeedsStatusBarAppearanceUpdate()
    }

    private func updateModeTitles() {
        modeControl.setTitle(TabGroupNames.title(of: store.currentGroupID, in: store), forSegmentAt: 1)
        let privateCount = store.privateTabs.count
        modeControl.setTitle(privateCount == 0 ? "Private" : "\(privateCount) Private", forSegmentAt: 0)
        modeControl.accessibilityValue = store.currentGroup?.title
        layoutGroupMenuButton()
    }

    /// The group menu sits over the Tabs segment while that side is on screen (a tap on the
    /// Private side still switches), with a small chevron after the title.
    private func layoutGroupMenuButton() {
        let normal = !store.isPrivate
        groupMenuButton.isHidden = !normal
        groupChevron.isHidden = !normal
        guard modeControl.bounds.width > 0 else { return }
        let segment = modeControl.bounds.width / 2
        let frame = modeControl.convert(CGRect(x: segment, y: 0, width: segment, height: modeControl.bounds.height), to: modeGlass.contentView)
        groupMenuButton.frame = frame
        let title = modeControl.titleForSegment(at: 1) ?? ""
        let font = Design.font(.subheadline, weight: .semibold)
        let textWidth = min(ceil((title as NSString).size(withAttributes: [.font: font]).width), frame.width - 30)
        let chevron: CGFloat = 10
        groupChevron.frame = CGRect(x: min(frame.midX + textWidth / 2 + 4, frame.maxX - chevron - 6), y: frame.midY - chevron / 2,
                                    width: chevron, height: chevron)
        groupMenuButton.accessibilityLabel = title
        groupMenuButton.accessibilityHint = "Tab groups"
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        background.frame = view.bounds
        collection.frame = view.bounds
        emptyView.frame = view.bounds.inset(by: UIEdgeInsets(top: view.safeAreaInsets.top + 60, left: 0, bottom: view.safeAreaInsets.bottom + 80, right: 0))
        layoutToolbar()
        layoutTopBar()
        // A new size with the overview open (rotation, folding): the current card stays in view.
        if view.bounds.size != laidOutSize {
            let resized = laidOutSize != .zero
            laidOutSize = view.bounds.size
            if resized {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    _ = self.cardFrame(for: self.store.selected?.id, in: self.view)
                }
            }
        }
    }

    private var laidOutSize = CGSize.zero

    private func layoutToolbar() {
        let bounds = view.bounds, safe = view.safeAreaInsets
        let height = Design.phoneBarHeight
        // Safari: a little further in than the browser's bar, as far from the sides as from the bottom.
        let edge = PhoneChrome.barEdge(safe) + 4
        let y = bounds.height - edge - height
        var x0 = max(safe.left, edge), x1 = bounds.width - max(safe.right, edge)
        if x1 - x0 > 620 { let mid = (x0 + x1) / 2; x0 = mid - 310; x1 = mid + 310 }
        toolbar.frame = CGRect(x: 0, y: y - 20, width: bounds.width, height: bounds.height - y + 20)
        let localY: CGFloat = 20
        newTabButton.frame = CGRect(x: x0, y: localY, width: height, height: height)
        doneButton.frame = CGRect(x: x1 - height, y: localY, width: height, height: height)
        let room = doneButton.frame.minX - newTabButton.frame.maxX
        let modeWidth = min(220, room - 28)
        modeGlass.frame = CGRect(x: newTabButton.frame.maxX + (room - modeWidth) / 2, y: localY, width: modeWidth, height: height)
        modeControl.frame = modeGlass.contentView.bounds.insetBy(dx: 5, dy: 5)
        layoutGroupMenuButton()
        collection.contentInset.bottom = height + 16
        collection.verticalScrollIndicatorInsets.bottom = height + 16
    }

    // MARK: Layout

    static func columns(for width: CGFloat) -> Int {
        switch width {
        case ..<520: return 2
        case ..<820: return 3
        case ..<1100: return 4
        default: return 5
        }
    }

    /// Cards keep the page's shape, but not taller than Safari's.
    private var cardAspect: CGFloat {
        let page = browser.pageContainer.bounds
        guard page.width > 0 else { return 1.4 }
        return min(max(page.height / page.width, 0.72), 1.42)
    }

    /// The status bar's share of the page's height: cut off the top of cards.
    var topCrop: CGFloat {
        let page = browser.pageContainer.bounds
        let statusBar = browser.view.window?.safeAreaInsets.top ?? 0
        return page.height > 0 ? min(statusBar / page.height, 0.2) : 0
    }

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            let width = environment.container.effectiveContentSize.width
            let kind = self?.dataSource?.sectionIdentifier(for: index)
            if kind == .pinned { return Self.pinnedSection(width: width) }
            let columns = Self.columns(for: width)
            let spacing: CGFloat = width > 600 ? 24 : 16
            let inset: CGFloat = width > 600 ? 28 : 16
            let itemWidth = floor((width - 2 * inset - CGFloat(columns - 1) * spacing) / CGFloat(columns))
            let aspect = self?.cardAspect ?? 1.4
            let itemHeight = ceil(itemWidth * aspect) + TabOverviewCell.titleHeight
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(itemWidth), heightDimension: .absolute(itemHeight)))
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(itemHeight)),
                repeatingSubitem: item, count: columns)
            group.interItemSpacing = .fixed(spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = width > 600 ? 22 : 16
            section.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: inset, bottom: 24, trailing: inset)
            if case .results? = kind {
                let header = NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(34)),
                    elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
                header.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
                section.boundarySupplementaryItems = [header]
            }
            return section
        }
    }

    /// Pinned tabs: compact tiles, twice as many across as cards (Safari's pinned row).
    private static func pinnedSection(width: CGFloat) -> NSCollectionLayoutSection {
        let columns = min(8, columns(for: width) * 2)
        let spacing: CGFloat = width > 600 ? 14 : 10
        let inset: CGFloat = width > 600 ? 28 : 16
        let itemWidth = floor((width - 2 * inset - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        let height = TabOverviewPinnedCell.height(for: itemWidth)
        let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(itemWidth), heightDimension: .absolute(height)))
        let group = NSCollectionLayoutGroup.horizontal(
            layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)),
            repeatingSubitem: item, count: columns)
        group.interItemSpacing = .fixed(spacing)
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = 12
        section.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: inset, bottom: 18, trailing: inset)
        return section
    }

    // MARK: Data

    /// The sections on screen: pinned tiles and cards; while searching, the matches of
    /// every list of this mode, under their group's name.
    static func sections(for store: TabStore, query: String) -> [(OverviewSection, [Tab])] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else {
            let tabs = store.visibleTabs
            let pinned = tabs.filter(\.isPinned)
            return (pinned.isEmpty ? [] : [(.pinned, pinned)]) + [(.tabs, tabs.filter { !$0.isPinned })]
        }
        func matches(_ tab: Tab) -> Bool {
            tab.title.lowercased().contains(query) || (tab.url?.absoluteString.lowercased().contains(query) ?? false)
        }
        if store.isPrivate { return [(.results(nil), store.privateTabs.filter(matches))].filter { !$0.1.isEmpty } }
        // The group on screen first, then the others in order.
        let order = [store.currentGroupID] + ([nil] + store.groups.map(\.id)).filter { $0 != store.currentGroupID }
        let lists = order.map { id in (OverviewSection.results(id), store.tabs(inGroup: id).filter(matches)) }.filter { !$0.1.isEmpty }
        // One list only (no groups): no header.
        if lists.count == 1, store.groups.isEmpty { return [(.tabs, lists[0].1)] }
        return lists
    }

    private func applySnapshot(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<OverviewSection, OverviewItem>()
        let sections = Self.sections(for: store, query: filter)
        var count = 0
        for (section, tabs) in sections {
            snapshot.appendSections([section])
            // A tab that is pinned or unpinned becomes another item (a tile or a card), never
            // a reconfigured one.
            snapshot.appendItems(tabs.map { OverviewItem(id: $0.id, tile: section == .pinned) }, toSection: section)
            count += tabs.count
        }
        // Cards already shown whose "current" ring or content may have changed.
        let shown = Set(dataSource.snapshot().itemIdentifiers)
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { shown.contains($0) })
        dataSource.apply(snapshot, animatingDifferences: animated && view.window != nil)
        updateEmptyState(count: count)
        updateModeTitles()
    }

    private func updateEmptyState(count: Int) {
        if count > 0 {
            emptyView.isHidden = true
        } else {
            emptyView.isHidden = false
            emptyView.show(!filter.isEmpty ? .noMatches : (store.isPrivate ? .privateBrowsing : .noTabs), accent: accent)
        }
    }

    private func configure(_ cell: TabOverviewCell, tab: Tab) {
        cell.configure(tab: tab, isCurrent: tab === store.selected, accent: accent, imageAspect: cardAspect, topCrop: topCrop)
        cell.card.alpha = hiddenCard == tab.id ? 0 : 1
        cell.onClose = { [weak self, weak tab] in
            guard let self, let tab else { return }
            KiteHaptics.light()
            self.store.close(tab)
        }
        cell.onAudio = { [weak tab] in
            guard let tab else { return }
            KiteHaptics.selection()
            tab.setMuted(!tab.isMuted)
        }
    }

    private func storeChanged(_ event: TabStore.Event) {
        switch event {
        case .inserted, .removed, .moved:
            // The cards close ranks on a spring (Safari), not the collection view's fixed curve:
            // the batch update inherits the enclosing animation's timing.
            if view.window != nil, !UIAccessibility.isReduceMotionEnabled {
                Design.spring(Design.cardSpring) { self.applySnapshot(animated: true) }
            } else {
                applySnapshot(animated: true)
            }
        case .selected:
            applySnapshot(animated: true)
        case .reset:
            let list = (store.isPrivate, store.currentGroupID)
            if list != shownList {
                // Another group: the cards crossfade (not a reshuffle).
                shownList = list
                if view.window != nil, filter.isEmpty {
                    UIView.transition(with: collection, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                        self.applySnapshot(animated: false)
                        self.collection.setContentOffset(CGPoint(x: 0, y: -self.collection.adjustedContentInset.top), animated: false)
                    }
                    return
                }
            }
            applySnapshot(animated: true)
        case .modeChanged:
            shownList = (store.isPrivate, store.currentGroupID)
            applyLook()
            applySnapshot(animated: false)
        case .tab(let tab, let change):
            guard [.title, .favicon, .snapshot, .url, .audio].contains(change), let item = item(for: tab.id) else { return }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems([item])
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    /// The item showing tab `id` (a tile or a card), if any.
    private func item(for id: UUID) -> OverviewItem? {
        let snapshot = dataSource.snapshot()
        return [OverviewItem(id: id, tile: false), OverviewItem(id: id, tile: true)].first { snapshot.indexOfItem($0) != nil }
    }

    // MARK: Top bar

    private static let topButton: CGFloat = 40

    private func buildTopBar() {
        view.addSubview(topBar)
        topBar.contentView.addSubview(searchGlass)
        topBar.contentView.addSubview(moreButton)
        searchIcon.tintColor = Design.textPrimary
        searchIcon.contentMode = .center
        searchGlass.contentView.addSubview(searchIcon)
        searchField.placeholder = "Search Tabs"
        searchField.backgroundColor = .clear
        searchField.borderStyle = .none
        searchField.leftView = nil
        searchField.font = Design.font(.body)
        searchField.adjustsFontForContentSizeCategory = true
        searchField.returnKeyType = .search
        searchField.clearButtonMode = .whileEditing
        searchField.accessibilityIdentifier = "searchTabs"
        searchField.delegate = self
        searchField.alpha = 0
        searchField.addTarget(self, action: #selector(searchChanged(_:)), for: .editingChanged)
        searchGlass.contentView.addSubview(searchField)
        searchGlass.isAccessibilityElement = false
        let tap = UITapGestureRecognizer(target: self, action: #selector(searchTapped))
        searchGlass.addGestureRecognizer(tap)
        searchIcon.isAccessibilityElement = true
        searchIcon.accessibilityLabel = "Search Tabs"
        searchIcon.accessibilityTraits = .button
        searchIcon.accessibilityIdentifier = "overviewSearch"
        searchIcon.isUserInteractionEnabled = false
        moreButton.button.accessibilityIdentifier = "overviewMore"
        moreButton.button.showsMenuAsPrimaryAction = true
        moreButton.button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements() ?? [])
        }])
    }

    private func layoutTopBar() {
        let bounds = view.bounds, safe = view.safeAreaInsets
        let side = Self.topButton
        var x0 = safe.left + 20, x1 = bounds.width - safe.right - 20
        if x1 - x0 > 760 { let mid = (x0 + x1) / 2; x0 = mid - 380; x1 = mid + 380 }
        // No status bar above (the Duo's displays keep it in a side column): clear the edge.
        let y = safe.top + (safe.top > 20 ? 4 : 16)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: y + side + 8)
        moreButton.frame = CGRect(x: x1 - side, y: y, width: side, height: side)
        searchGlass.frame = CGRect(x: x0, y: y, width: searching ? moreButton.frame.minX - 10 - x0 : side, height: side)
        searchIcon.frame = CGRect(x: 0, y: 0, width: side, height: side)
        searchField.frame = CGRect(x: side - 6, y: 0, width: max(0, searchGlass.bounds.width - side), height: side)
        collection.contentInset.top = y - safe.top + side + 8
        collection.verticalScrollIndicatorInsets.top = y - safe.top + side + 8
    }

    @objc private func searchTapped() {
        guard !searching else { return }
        setSearching(true)
        searchField.becomeFirstResponder()
    }

    private func setSearching(_ on: Bool) {
        searching = on
        Design.spring(Design.barSpring) {
            self.layoutTopBar()
            self.searchField.alpha = on ? 1 : 0
        }
    }

    @objc private func searchChanged(_ field: UITextField) {
        filter = field.text ?? ""
        applySnapshot(animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        // Nothing typed: the field folds back into its button.
        if (textField.text ?? "").isEmpty { setSearching(false) }
    }

    /// Safari's "…": reopen, recently closed, bookmark and copy all, arrange, the group on
    /// screen (rename, delete), close all.
    private func moreMenuElements() -> [UIMenuElement] {
        let store = self.store
        var elements: [UIMenuElement] = []
        var reopen: [UIMenuElement] = []
        if !RecentlyClosed.shared.entries(for: store).isEmpty {
            let last = UIAction(title: "Reopen Last Closed Tab", image: UIImage(systemName: "arrow.uturn.backward")) { _ in
                store.reopenClosedTab()
            }
            last.accessibilityIdentifier = "reopenLastClosed"
            reopen.append(last)
        }
        if let recent = TabMenus.recentlyClosedMenu(in: browser) { reopen.append(recent) }
        if !reopen.isEmpty { elements.append(UIMenu(options: .displayInline, children: reopen)) }
        let all = TabMenus.allTabsActions(in: browser)
        if !all.isEmpty { elements.append(UIMenu(options: .displayInline, children: all)) }
        let tabs = store.visibleTabs.filter { !$0.isPinned }
        if tabs.count > 1 {
            let pinnedCount = store.visibleTabs.count - tabs.count
            func arrange(_ key: @escaping (Tab) -> String) {
                let sorted = tabs.sorted { key($0).localizedStandardCompare(key($1)) == .orderedAscending }
                for (index, tab) in sorted.enumerated() { store.move(tab, to: pinnedCount + index) }
            }
            elements.append(UIMenu(title: "Arrange Tabs By", image: UIImage(systemName: "arrow.up.arrow.down"), children: [
                UIAction(title: "Title") { _ in arrange { $0.title } },
                UIAction(title: "Website") { _ in arrange { SiteIconView.displayName(url: $0.url, title: $0.title) } },
            ]))
        }
        let group = TabGroupNames.currentGroupElements(in: browser, sourceView: moreButton)
        if !group.isEmpty { elements.append(UIMenu(options: .displayInline, children: group)) }
        if !tabs.isEmpty {
            let title = tabs.count == 1 ? "Close Tab" : "Close All \(tabs.count) Tabs"
            let close = UIAction(title: title, image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                self?.confirmCloseAll()
            }
            close.accessibilityIdentifier = "overviewCloseAll"
            elements.append(UIMenu(options: .displayInline, children: [close]))
        }
        // Settings, last (as in the page menu): Settings opens over the overview.
        let browser = self.browser
        let settings = UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { _ in Panels.showSettings(browser) }
        settings.accessibilityIdentifier = "overviewSettings"
        elements.append(UIMenu(options: .displayInline, children: [settings]))
        return elements
    }

    /// Closes the list's tabs except pinned ones (Safari keeps them).
    private func confirmCloseAll() {
        let store = self.store
        let count = store.visibleTabs.filter { !$0.isPinned }.count
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: count == 1 ? "Close Tab" : "Close All \(count) Tabs", style: .destructive) { _ in
            KiteHaptics.medium()
            store.closeAll(isPrivate: store.isPrivate)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = moreButton
        present(sheet, animated: true)
    }

    private func modeChanged() {
        KiteHaptics.selection()
        store.setPrivate(modeControl.selectedSegmentIndex == 0)
    }

    private func newTab() {
        let browser = self.browser
        let isPrivate = store.isPrivate
        browser.store.open(nil, isPrivate: isPrivate)
        dismiss(animated: true) { browser.chrome?.focusAddressBar() }
    }

    private func done() {
        if store.visibleTabs.isEmpty { store.open(nil) }
        dismiss(animated: true)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath)?.id, let tab = store.tab(id: id) else { return }
        store.select(tab)
        dismiss(animated: true)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let id = dataSource.itemIdentifier(for: indexPath)?.id, let tab = store.tab(id: id) else { return nil }
        let browser = self.browser
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { _ in
            TabMenus.menu(for: tab, in: browser)
        }
    }

    // MARK: Reorder (drag and drop)

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard filter.isEmpty, let id = dataSource.itemIdentifier(for: indexPath)?.id, let tab = store.tab(id: id) else { return [] }
        let provider = tab.url.map { NSItemProvider(object: $0 as NSURL) } ?? NSItemProvider()
        let item = UIDragItem(itemProvider: provider)
        item.localObject = id
        return [item]
    }

    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        if let pinned = collectionView.cellForItem(at: indexPath) as? TabOverviewPinnedCell {
            let parameters = UIDragPreviewParameters()
            parameters.visiblePath = UIBezierPath(roundedRect: pinned.tileFrame, cornerRadius: TabOverviewPinnedCell.radius)
            return parameters
        }
        guard let cell = collectionView.cellForItem(at: indexPath) as? TabOverviewCell else { return nil }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: cell.cardFrame, cornerRadius: TabOverviewCell.cardRadius)
        return parameters
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard session.localDragSession != nil, filter.isEmpty else { return UICollectionViewDropProposal(operation: .forbidden) }
        return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        guard let destination = coordinator.destinationIndexPath,
              let item = coordinator.items.first, let id = item.dragItem.localObject as? UUID, let tab = store.tab(id: id) else { return }
        // Into the pinned row pins, out of it unpins (Safari).
        let toPinned = dataSource.sectionIdentifier(for: destination.section) == .pinned
        if tab.isPinned != toPinned { store.setPinned(tab, toPinned) }
        let pinnedCount = store.pinnedTabs.count
        store.move(tab, to: toPinned ? destination.item : pinnedCount + destination.item)
        coordinator.drop(item.dragItem, toItemAt: destination)
        KiteHaptics.light()
    }

    // MARK: Zoom transition

    /// The frame of `id`'s card in `view`'s coordinates (scrolling it into view first).
    func cardFrame(for id: UUID?, in target: UIView) -> CGRect? {
        guard let id, let item = item(for: id), let indexPath = dataSource.indexPath(for: item) else { return nil }
        collection.layoutIfNeeded()
        if let attributes = collection.layoutAttributesForItem(at: indexPath) {
            let visible = collection.bounds.inset(by: collection.adjustedContentInset)
            if !visible.contains(attributes.frame) {
                collection.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
                collection.layoutIfNeeded()
            }
        }
        if let pinned = collection.cellForItem(at: indexPath) as? TabOverviewPinnedCell {
            pinned.layoutIfNeeded()
            return pinned.contentView.convert(pinned.tileFrame, to: target)
        }
        guard let cell = collection.cellForItem(at: indexPath) as? TabOverviewCell else { return nil }
        cell.layoutIfNeeded()
        return cell.contentView.convert(cell.cardFrame, to: target)
    }

    fileprivate func setCardHidden(_ id: UUID?) {
        hiddenCard = id
        for case let cell as TabOverviewCell in collection.visibleCells {
            cell.card.alpha = cell.tabID != nil && cell.tabID == id ? 0 : 1
        }
        for case let cell as TabOverviewPinnedCell in collection.visibleCells {
            cell.tile.alpha = cell.tabID != nil && cell.tabID == id ? 0 : 1
        }
    }

    fileprivate var chromeViews: [UIView] { [collection, toolbar, emptyView, topBar] }
    fileprivate var backgroundView: UIView { background }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        interactivePresentation ?? TabOverviewTransition(presenting: true)
    }

    func interactionControllerForPresentation(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        defer { interactivePresentation = nil }
        guard let transition = interactivePresentation, transition === animator else { return nil }
        return transition
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        TabOverviewTransition(presenting: false)
    }
}

/// A tab in the overview: as a pinned tile or as a card.
struct OverviewItem: Hashable {
    let id: UUID
    let tile: Bool
}

/// The overview's sections: pinned tiles, cards, and search results per list.
enum OverviewSection: Hashable {
    case pinned
    case tabs
    /// Search results of one list (nil: the ungrouped tabs; private: the private tabs).
    case results(UUID?)
}

/// The page zooms into its card (presenting) and the chosen card zooms out to the page.
/// Presenting can follow a finger (the swipe up on the iPhone bar): the page's bottom edge
/// stays under the finger while it shrinks toward its card, and the release springs it in
/// or back with the finger's speed. Only a snapshot moves (frames of a plain clip view, no
/// layout of the web view). The live bars ride above the zoom, fading out on the way in
/// and in on the way out, so neither end jumps. Reduce Motion: a cross-fade.
@MainActor
final class TabOverviewTransition: NSObject, UIViewControllerAnimatedTransitioning, UIViewControllerInteractiveTransitioning {
    let presenting: Bool
    /// Driven by `update` / `end` (a finger); otherwise it runs on its own.
    let interactive: Bool
    private var context: UIViewControllerContextTransitioning?
    private var animator: UIViewPropertyAnimator?
    private weak var overview: TabOverviewController?

    // The zoom: a clipping view with the page's picture inside.
    private let clip = UIView()
    private var content: UIView?
    private var pageFrame = CGRect.zero
    private var cardFrame = CGRect.zero
    private var contentAspect: CGFloat = 1
    private var crop: CGFloat = 0
    private var startRadius: CGFloat = 0
    /// The chrome's view, lifted above the zoom for the transition.
    private weak var chromeView: UIView?
    private weak var chromeHome: UIView?
    private var chromeIndex = 0
    private var progress: CGFloat = 0
    private var ended = false
    /// Interactive: set up only once UIKit has started the transition.
    private var pendingEnd: (CGPoint, CGPoint, Bool)?
    private var lastTranslation = CGPoint.zero

    init(presenting: Bool, interactive: Bool = false) {
        self.presenting = presenting
        self.interactive = interactive
    }

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled || !UIView.areAnimationsEnabled }

    nonisolated func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval {
        Design.zoomSpring
    }

    nonisolated func animateTransition(using context: UIViewControllerContextTransitioning) {
        MainActor.assumeIsolated {
            self.context = context
            if prepare(context) { run(to: 1, velocity: 0) } else { crossFade(context) }
        }
    }

    nonisolated var wantsInteractiveStart: Bool { interactive }

    nonisolated func startInteractiveTransition(_ context: UIViewControllerContextTransitioning) {
        MainActor.assumeIsolated {
            self.context = context
            guard prepare(context) else {
                // No picture to zoom: the overview simply fades in when the finger lifts.
                if let (translation, velocity, cancelled) = pendingEnd { end(translation: translation, velocity: velocity, cancelled: cancelled) }
                return
            }
            update(translation: lastTranslation)
            if let (translation, velocity, cancelled) = pendingEnd { end(translation: translation, velocity: velocity, cancelled: cancelled) }
        }
    }

    // MARK: Finger

    /// Distance the finger travels for the whole zoom: the page's bottom edge to the card's.
    private var travel: CGFloat { max(120, pageFrame.maxY - cardFrame.maxY) }

    func update(translation: CGPoint) {
        lastTranslation = translation
        guard interactive, !ended, content != nil, let context else { return }
        var value = -translation.y / travel
        // Past the card: resist.
        if value > 1 { value = 1 + (value - 1) / (1 + (value - 1) * 3) }
        progress = max(0, value)
        apply(progress, offset: CGPoint(x: translation.x * (1 - min(progress, 1) * 0.5), y: 0))
        context.updateInteractiveTransition(min(progress, 1))
    }

    func end(translation: CGPoint, velocity: CGPoint, cancelled: Bool) {
        guard interactive, !ended else { return }
        guard let context else { pendingEnd = (translation, velocity, cancelled); return }
        ended = true
        // Where the finger would come to rest (UIScrollView's projection).
        let projected = -(translation.y + velocity.y * 0.2) / travel
        let finish = !cancelled && velocity.y < 300 && (projected > 0.3 || velocity.y < -500)
        guard content != nil else {
            if finish {
                context.finishInteractiveTransition()
                crossFade(context)
            } else {
                context.cancelInteractiveTransition()
                context.completeTransition(false)
            }
            return
        }
        if finish { context.finishInteractiveTransition() } else { context.cancelInteractiveTransition() }
        let remaining = (finish ? 1 - progress : progress) * travel
        let speed = abs(velocity.y) / max(remaining, 24)
        if finish { KiteHaptics.light() }
        run(to: finish ? 1 : 0, velocity: min(speed, 12), from: CGPoint(x: translation.x * (1 - min(progress, 1) * 0.5), y: 0))
    }

    // MARK: Building

    /// Sets the stage; false when there is nothing to zoom (no card or picture, Reduce Motion).
    private func prepare(_ context: UIViewControllerContextTransitioning) -> Bool {
        let key: UITransitionContextViewControllerKey = presenting ? .to : .from
        guard let overview = context.viewController(forKey: key) as? TabOverviewController else { return false }
        self.overview = overview
        let container = context.containerView
        if presenting {
            overview.view.frame = context.finalFrame(for: overview)
            container.addSubview(overview.view)
        }
        overview.view.layoutIfNeeded()
        let browser = overview.browser
        let page = browser.pageContainer
        pageFrame = page.convert(page.bounds, to: container)
        let tab = browser.store.selected
        guard !reduceMotion, let card = overview.cardFrame(for: tab?.id, in: container) else {
            if presenting { overview.view.alpha = 0 }
            return false
        }
        cardFrame = card

        let picture: UIView?
        if !presenting, let image = tab?.snapshot, tab?.isBlank == false {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            picture = imageView
            contentAspect = image.size.width > 0 ? image.size.height / image.size.width : 1
            crop = overview.topCrop
        } else {
            picture = page.snapshotView(afterScreenUpdates: !presenting)
            contentAspect = pageFrame.height / max(pageFrame.width, 1)
            // The live page's picture is cropped like the cards when there is a snapshot.
            crop = presenting && tab?.isBlank == false ? overview.topCrop : 0
        }
        guard let picture else {
            if presenting { overview.view.alpha = 0 }
            return false
        }
        content = picture
        clip.clipsToBounds = true
        clip.layer.cornerCurve = .continuous
        clip.backgroundColor = Design.pageBackground
        clip.isUserInteractionEnabled = false
        clip.addSubview(picture)
        container.addSubview(clip)
        // Screens with round corners: the page starts with the screen's as it leaves the edges.
        startRadius = Design.pageCornerRadius(in: page.window)

        // The bars ride above the zoom (live: glass and all), and go back afterwards.
        if let chrome = browser.chrome?.view, let home = chrome.superview, chrome.window === container.window {
            chromeView = chrome
            chromeHome = home
            chromeIndex = home.subviews.firstIndex(of: chrome) ?? home.subviews.count
            container.addSubview(chrome)
        }
        overview.setCardHidden(tab?.id)
        progress = presenting ? 0 : 1
        apply(progress, offset: .zero)
        return true
    }

    /// The zoom at `p` (0: the page, 1: the card), shifted by `offset`.
    private func apply(_ p: CGFloat, offset: CGPoint) {
        guard let content, let overview else { return }
        let t = min(max(p, 0), 1.2)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        let frame = CGRect(x: mix(pageFrame.minX, cardFrame.minX), y: mix(pageFrame.minY, cardFrame.minY),
                           width: mix(pageFrame.width, cardFrame.width), height: mix(pageFrame.height, cardFrame.height))
        clip.frame = frame.offsetBy(dx: offset.x, dy: offset.y)
        clip.layer.cornerRadius = t == 0 ? 0 : mix(startRadius, TabOverviewCell.cardRadius)
        let height = frame.width * contentAspect
        content.frame = CGRect(x: 0, y: -(height * crop * min(t, 1)).rounded(), width: frame.width, height: max(height, frame.height))
        let shown = min(max(p, 0), 1)
        // Faded out, never quite hidden: a view whose alpha drops below 0.01 (or comes back)
        // inside the animation makes UIKit walk its whole subtree and animate every view that
        // reacts to being shown (the glass bars, the cards): 20-40 ms of main thread in the
        // zoom's first frame, 1-2 dropped frames each way (docs/ios-performance.md, round 3).
        // 1.1 % is invisible.
        let faint: CGFloat = 0.011
        overview.backgroundView.alpha = max(shown, faint)
        for view in overview.chromeViews { view.alpha = max(shown, faint) }
        let scale = 1 + 0.06 * (1 - shown)
        overview.chromeViews.first?.transform = CGAffineTransform(scaleX: scale, y: scale)
        // The bars are gone by a third of the way.
        chromeView?.alpha = max(faint, 1 - shown * 3)
        // Faint bars take no touches (they would with an alpha above 1 %).
        chromeView?.isUserInteractionEnabled = 1 - shown * 3 > faint
    }

    /// Springs to `target` (1: the card, 0: the page) and completes the transition.
    private func run(to target: CGFloat, velocity: CGFloat, from offset: CGPoint = .zero) {
        let animator = Design.springAnimator(Design.zoomSpring, velocity: CGVector(dx: velocity, dy: velocity))
        self.animator = animator
        apply(progress, offset: offset)
        let toCard = presenting ? target : 1 - target
        animator.addAnimations { self.apply(toCard == 1 ? 1 : 0, offset: .zero) }
        animator.addCompletion { _ in self.finish(completed: target == 1) }
        animator.startAnimation()
    }

    private func finish(completed: Bool) {
        guard let context else { return }
        let overview = self.overview
        overview?.setCardHidden(nil)
        overview?.chromeViews.first?.transform = .identity
        restoreChrome()
        if presenting {
            clip.removeFromSuperview()
            context.completeTransition(completed)
        } else {
            // The page is underneath now; the picture fades so a stale snapshot never pops.
            overview?.view.removeFromSuperview()
            context.completeTransition(completed)
            let clip = self.clip
            UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction]) { clip.alpha = 0 } completion: { _ in
                clip.removeFromSuperview()
            }
        }
    }

    private func restoreChrome() {
        guard let chrome = chromeView, let home = chromeHome else { return }
        chrome.alpha = 1
        chrome.isUserInteractionEnabled = true
        home.insertSubview(chrome, at: min(chromeIndex, home.subviews.count))
        chromeView = nil
    }

    /// No zoom: the overview fades in or out (Reduce Motion, nothing to zoom from).
    private func crossFade(_ context: UIViewControllerContextTransitioning) {
        let key: UITransitionContextViewControllerKey = presenting ? .to : .from
        guard let overview = context.viewController(forKey: key) as? TabOverviewController else {
            context.completeTransition(true); return
        }
        if presenting, overview.view.superview == nil {
            overview.view.frame = context.finalFrame(for: overview)
            context.containerView.addSubview(overview.view)
        }
        overview.view.alpha = presenting ? 0 : 1
        overview.backgroundView.alpha = 1
        for view in overview.chromeViews { view.alpha = 1 }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut]) {
            overview.view.alpha = self.presenting ? 1 : 0
        } completion: { _ in
            if !self.presenting { overview.view.removeFromSuperview() }
            context.completeTransition(!context.transitionWasCancelled)
        }
    }
}
