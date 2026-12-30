import UIKit

/// The start page of a blank tab: Safari's start page in the look of the Mac's Horizontal
/// new tab page. Kite's picture full bleed under the bars (or the user's photo, or the plain
/// gradient), Favorites and Frequently Visited as the Mac's glass tiles, the Reading List
/// when it has items. Sections without items don't show. Private
/// tabs get the private page (`StartPagePrivateView`): nothing from the normal session.
///
/// Native views, no web view (a web view would start a web content process just to show a
/// few tiles). The picture is decoded once off the main thread and shared
/// (`StartPageWallpaper`); until it comes the page is the picture's night sky.
@MainActor
final class StartPageController: UIViewController {
    enum Section: Int { case favorites, frequent, reading }

    /// A cell's identity: the section, the site (by URL and title) and, for the same site
    /// twice in one section, which one. The date is not part of it (a new visit doesn't
    /// replace the tile).
    struct Item: Hashable {
        let section: Section
        let site: SiteItem?
        let occurrence: Int
        let text: String

        static func == (a: Item, b: Item) -> Bool {
            a.section == b.section && a.site?.url == b.site?.url && a.occurrence == b.occurrence && a.text == b.text
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(section)
            hasher.combine(site?.url)
            hasher.combine(occurrence)
            hasher.combine(text)
        }

        static func items(_ sites: [SiteItem], _ section: Section) -> [Item] {
            var seen: [URL: Int] = [:]
            return sites.map { site in
                let occurrence = seen[site.url, default: 0]
                seen[site.url] = occurrence + 1
                return Item(section: section, site: site, occurrence: occurrence, text: site.title)
            }
        }
    }

    unowned let browser: BrowserViewController
    private let store: TabStore
    private let backdrop = StartPageBackdropView()
    private let layout = StartPageFlowLayout()
    private(set) lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var privateView: StartPagePrivateView?
    private(set) var metrics = StartPageMetrics.make(width: 390, height: 844)
    private var laidOutSize = CGSize.zero
    private(set) var surface: StartPageSurface = .picture
    private var isPrivate = false
    private var storeObserver: UUID?
    private var observers: [NSObjectProtocol] = []
    private var reloadAfterDrag = false
    private(set) var isOnScreen = false
    /// The first start page of the process shows at once (launch); later ones fade in.
    private static var hasAppeared = false

    init(browser: BrowserViewController) {
        self.browser = browser
        self.store = browser.store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let storeObserver { MainActor.assumeIsolated { store.removeObserver(storeObserver) } }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "startPage"
        view.backgroundColor = Design.startPageNightSky
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)

        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .onDrag
        // Only the bars' insets (top and bottom): the grid places itself between the side
        // safe areas (`StartPageMetrics`), in the page's own coordinates.
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.delegate = self
        collectionView.dragDelegate = self
        collectionView.dropDelegate = self
        collectionView.dragInteractionEnabled = true
        collectionView.reorderingCadence = .fast
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collectionView)
        layout.page = self
        configureDataSource()

        StartPageWallpaper.register(self)
        loadPicture(animated: false)
        observe()
        reload(animated: false)
    }

    private func observe() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { body(note) }
            })
        }
        on(DataSources.didChange) { [weak self] _ in self?.reload(animated: true) }
        on(StartPageWallpaper.didChange) { [weak self] _ in
            self?.loadPicture(animated: true)
            self?.reload(animated: false)
        }
        on(.preferencesDidChange) { [weak self] note in
            guard let key = note.userInfo?["key"] as? String, Preferences.StartPageKey.all.contains(key) else { return }
            self?.reload(animated: true)
        }
        storeObserver = store.observe { [weak self] event in
            switch event {
            case .modeChanged, .reset: self?.reload(animated: true)
            default: break
            }
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (self: StartPageController, _: UITraitCollection) in
            self.updateMetrics(force: true)
        }
    }

    // MARK: Appearing and disappearing

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard let parent else { return }
        parent.setNeedsStatusBarAppearanceUpdate()
        // A new tab: the page cross-fades in over what was there (not at launch).
        guard Self.hasAppeared, view.window != nil, UIView.areAnimationsEnabled else { return }
        view.alpha = 0
        UIViewPropertyAnimator(duration: 0.22, curve: .easeOut) { self.view.alpha = 1 }.startAnimation()
    }

    /// Leaving (a page painted over it, another tab): the browser takes the view out at once,
    /// so a snapshot of it fades out over what comes next.
    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        guard parent == nil, let container = view.superview, view.window != nil, UIView.areAnimationsEnabled,
              let snapshot = view.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.frame = view.frame
        snapshot.isUserInteractionEnabled = false
        container.insertSubview(snapshot, aboveSubview: view)
        let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeOut) { snapshot.alpha = 0 }
        fade.addCompletion { _ in snapshot.removeFromSuperview() }
        fade.startAnimation()
        let browser = self.browser
        DispatchQueue.main.async { browser.setNeedsStatusBarAppearanceUpdate() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isOnScreen = true
        if backdrop.needsPicture { loadPicture(animated: false) }
        reload(animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Self.hasAppeared = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        isPrivate || surface == .picture ? .lightContent : .default
    }

    // MARK: Picture

    private func loadPicture(animated: Bool) {
        let source = StartPageWallpaper.setting
        backdrop.setPlain(source == .none)
        guard source != .none else { return }
        StartPageWallpaper.load { [weak self] image in
            guard let self else { return }
            self.backdrop.show(image, crop: StartPageWallpaper.crop(for: StartPageWallpaper.imageSource),
                               animated: animated || self.view.window != nil)
        }
    }

    /// Memory warning while off screen (`StartPageWallpaper.releaseIfHidden`).
    func dropPicture() { backdrop.dropPicture() }

    // MARK: Data

    /// Reads favorites, frequently visited and the reading list again and
    /// applies them (animated only on screen, never with Reduce Motion).
    func reload(animated: Bool, reconfigure: Bool = false) {
        guard isViewLoaded else { return }
        if collectionView.hasActiveDrag || collectionView.hasActiveDrop { reloadAfterDrag = true; return }
        UITestSupport.applyDemoDataIfRequested()
        let wasPrivate = isPrivate
        isPrivate = store.isPrivate
        let newSurface: StartPageSurface = StartPageWallpaper.setting == .none ? .plain : .picture
        let surfaceChanged = newSurface != surface
        surface = newSurface
        if isPrivate != wasPrivate || privateView == nil && isPrivate { applyMode(animated: animated && view.window != nil) }
        if surfaceChanged { setNeedsStatusBarAppearanceUpdate() }
        guard !isPrivate else { return }

        let prefs = Preferences.shared
        let favorites = prefs.startPageShowsFavorites ? DataSources.favorites() : []
        let hidden = Set(prefs.startPageHiddenSites)
        let frequent = prefs.startPageShowsFrequent
            ? Array(DataSources.frequentlyVisited().filter { !hidden.contains(BookmarkStore.key($0.url)) }.prefix(metrics.columns * 2)) : []
        let reading = prefs.startPageShowsReadingList ? Array(DataSources.readingList().prefix(metrics.regular ? 4 : 3)) : []

        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        if !favorites.isEmpty {
            snapshot.appendSections([.favorites])
            snapshot.appendItems(Item.items(favorites, .favorites))
        }
        if !frequent.isEmpty {
            snapshot.appendSections([.frequent])
            snapshot.appendItems(Item.items(frequent, .frequent))
        }
        if !reading.isEmpty {
            snapshot.appendSections([.reading])
            snapshot.appendItems(Item.items(reading, .reading))
        }
        if reconfigure {
            // New tile sizes: the cells already on screen take them, animated with the layout.
            let current = Set(dataSource.snapshot().itemIdentifiers)
            snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(current.contains))
        }
        if surfaceChanged {
            dataSource.applySnapshotUsingReloadData(snapshot)
        } else {
            let animate = animated && view.window != nil && !UIAccessibility.isReduceMotionEnabled
            dataSource.apply(snapshot, animatingDifferences: animate)
        }
    }

    private func configureDataSource() {
        let tile = UICollectionView.CellRegistration<StartPageTileCell, Item> { [weak self] cell, _, item in
            guard let self, let site = item.site else { return }
            cell.configure(site, metrics: self.metrics, surface: self.surface)
        }
        let reading = UICollectionView.CellRegistration<StartPageReadingCell, Item> { [weak self] cell, _, item in
            guard let self, let site = item.site else { return }
            cell.configure(site, surface: self.surface)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            switch item.section {
            case .favorites, .frequent: collectionView.dequeueConfiguredReusableCell(using: tile, for: indexPath, item: item)
            case .reading: collectionView.dequeueConfiguredReusableCell(using: reading, for: indexPath, item: item)
            }
        }
        let header = UICollectionView.SupplementaryRegistration<StartPageHeaderView>(elementKind: StartPageHeaderView.kind) {
            [weak self] view, _, indexPath in
            guard let self, let section = self.dataSource.sectionIdentifier(for: indexPath.section) else { return }
            view.configure(Self.title(for: section), surface: self.surface, inset: self.metrics.contentX + self.metrics.squareInset)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    static func title(for section: Section) -> String {
        switch section {
        case .favorites: "Favorites"
        case .frequent: "Frequently Visited"
        case .reading: "Reading List"
        }
    }

    // MARK: Mode

    private func applyMode(animated: Bool) {
        if isPrivate {
            let page = privateView ?? StartPagePrivateView(frame: view.bounds)
            page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            page.frame = view.bounds
            privateView = page
            view.addSubview(page)
            fade(in: page, out: [backdrop, collectionView], animated: animated)
        } else if let page = privateView {
            fade(in: nil, out: [page], animated: animated) { [weak self] in
                page.removeFromSuperview()
                if self?.privateView === page { self?.privateView = nil }
            }
            backdrop.isHidden = false
            collectionView.isHidden = false
            backdrop.alpha = 1
            collectionView.alpha = 1
        }
        view.backgroundColor = isPrivate ? Design.privateChrome : Design.startPageNightSky
        setNeedsStatusBarAppearanceUpdate()
    }

    private func fade(in shown: UIView?, out hidden: [UIView], animated: Bool, completion: (() -> Void)? = nil) {
        guard animated else {
            shown?.alpha = 1
            hidden.forEach { $0.isHidden = true }
            completion?()
            return
        }
        shown?.alpha = 0
        shown?.isHidden = false
        let animator = UIViewPropertyAnimator(duration: 0.3, curve: .easeInOut) {
            shown?.alpha = 1
            hidden.forEach { $0.alpha = 0 }
        }
        animator.addCompletion { _ in
            hidden.forEach { $0.isHidden = true; $0.alpha = 1 }
            completion?()
        }
        animator.startAnimation()
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyBarInsets()
        updateMetrics(force: false)
    }

    private func applyBarInsets() {
        let safe = view.safeAreaInsets
        let insets = UIEdgeInsets(top: safe.top, left: 0, bottom: safe.bottom, right: 0)
        guard collectionView.contentInset != insets else { return }
        let atTop = collectionView.contentOffset.y <= -collectionView.contentInset.top + 1
        collectionView.contentInset = insets
        collectionView.verticalScrollIndicatorInsets = insets
        if atTop { collectionView.contentOffset.y = -insets.top }
    }

    private func updateMetrics(force: Bool) {
        guard isViewLoaded, view.bounds.width > 0 else { return }
        let size = view.bounds.size
        // Resized on screen outside an animation (folding or unfolding, a window resized):
        // the picture glides to its new crop instead of jumping.
        let resized = laidOutSize != .zero && laidOutSize != size && view.window != nil
        laidOutSize = size
        let glide = resized && UIView.inheritedAnimationDuration == 0 && !UIAccessibility.isReduceMotionEnabled
        if glide {
            UIViewPropertyAnimator(duration: 0.4, dampingRatio: 1) { self.backdrop.layoutIfNeeded() }.startAnimation()
        }
        let safe = view.safeAreaInsets
        let new = StartPageMetrics.make(width: size.width, height: size.height, safeLeft: safe.left, safeRight: safe.right)
        guard force || new != metrics else { return }
        let old = metrics
        let anchor = scrollAnchor()
        metrics = new
        layout.invalidateLayout()
        if force {
            reload(animated: false)
            dataSource.applySnapshotUsingReloadData(dataSource.snapshot())
            restore(anchor)
        } else if new.columns != old.columns || new.regular != old.regular {
            // Another grid: tiles move to their new places (and sizes), Frequently Visited
            // may show more or fewer; the tile that was at the top stays at the top.
            reload(animated: glide || UIView.inheritedAnimationDuration > 0, reconfigure: true)
            restore(anchor)
        }
        // Section titles keep lining up with the squares: reconfiguring items leaves the
        // headers on screen as they were (a phone rotated from 4 to 8 columns).
        if !force { updateVisibleHeaders(glide: glide) }
    }

    /// Inside a rotation the titles move with it; on a fold they glide like the picture.
    private func updateVisibleHeaders(glide: Bool) {
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: StartPageHeaderView.kind) {
            guard let header = collectionView.supplementaryView(forElementKind: StartPageHeaderView.kind, at: indexPath) as? StartPageHeaderView,
                  let section = dataSource.sectionIdentifier(for: indexPath.section) else { continue }
            header.configure(Self.title(for: section), surface: surface, inset: metrics.contentX + metrics.squareInset)
            if glide {
                UIViewPropertyAnimator(duration: 0.4, dampingRatio: 1) { header.layoutIfNeeded() }.startAnimation()
            } else {
                header.layoutIfNeeded()
            }
        }
    }

    /// The first tile at the top of the scrolled page and its distance from the top (nil at
    /// the top of the page: it stays there).
    private func scrollAnchor() -> (item: Item, offset: CGFloat)? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        guard top > 1 else { return nil }
        let attributes = collectionView.indexPathsForVisibleItems
            .compactMap { collectionView.layoutAttributesForItem(at: $0) }
            .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        guard let first = attributes.first(where: { $0.frame.minY >= top - 1 }) ?? attributes.first,
              let item = dataSource.itemIdentifier(for: first.indexPath) else { return nil }
        return (item, first.frame.minY - collectionView.contentOffset.y)
    }

    private func restore(_ anchor: (item: Item, offset: CGFloat)?) {
        guard let anchor, let indexPath = dataSource.indexPath(for: anchor.item) else { return }
        collectionView.layoutIfNeeded()
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        let inset = collectionView.adjustedContentInset
        let minY = -inset.top
        let maxY = max(minY, collectionView.contentSize.height + inset.bottom - collectionView.bounds.height)
        collectionView.contentOffset.y = min(max(frame.minY - anchor.offset, minY), maxY)
    }

    /// What the flow layout asks (see `StartPageFlowLayout`).
    func columns(in section: Int) -> (count: Int, width: CGFloat, spacing: CGFloat, x: CGFloat)? {
        switch dataSource.sectionIdentifier(for: section) {
        case .favorites, .frequent: (metrics.columns, metrics.columnWidth, 0, metrics.contentX)
        case .reading: (readingColumns.count, readingColumns.width, readingColumns.spacing, metrics.contentX + metrics.squareInset)
        case nil: nil
        }
    }

    /// Reading list rows: between the outer squares' edges, two across in wide pages.
    private var readingColumns: (count: Int, width: CGFloat, spacing: CGFloat) {
        let width = metrics.contentWidth - metrics.squareInset * 2
        return width >= 700 ? (2, floor((width - 24) / 2), 24) : (1, width, 0)
    }

    // MARK: Actions

    private func open(_ url: URL) {
        browser.view.endEditing(true)
        browser.navigate(url.absoluteString)
    }

    private func favoriteNode(_ item: Item) -> BookmarkStore.Node? {
        guard item.section == .favorites, let url = item.site?.url else { return nil }
        let nodes = (BookmarkStore.shared.favorites.children ?? []).filter { !$0.isFolder && $0.url == url }
        return nodes.indices.contains(item.occurrence) ? nodes[item.occurrence] : nil
    }

    private func share(_ url: URL, from item: Item) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let indexPath = dataSource.indexPath(for: item), let cell = collectionView.cellForItem(at: indexPath) {
            sheet.popoverPresentationController?.sourceView = cell
            sheet.popoverPresentationController?.sourceRect = cell.bounds
        } else {
            sheet.popoverPresentationController?.sourceView = view
            sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        browser.presentOnTop(sheet)
    }

    func menu(for item: Item) -> UIMenu? {
        guard let site = item.site else { return nil }
        let url = site.url
        let store = self.store
        let opening: [UIMenuElement] = [
            UIAction(title: "Open", image: UIImage(systemName: "arrow.up.right.square")) { [weak self] _ in self?.open(url) },
            UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in
                store.open(url, isPrivate: false, select: false, afterCurrent: true)
            },
            UIAction(title: "Open in Private Tab", image: UIImage(systemName: "hand.raised")) { _ in
                store.open(url, isPrivate: true, select: true)
            },
        ]
        let sharing: [UIMenuElement] = [
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.url = url },
            UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.share(url, from: item) },
        ]
        var editing: [UIMenuElement] = []
        switch item.section {
        case .favorites:
            if let node = favoriteNode(item) {
                editing.append(UIAction(title: "Edit…", image: UIImage(systemName: "pencil")) { [weak self] _ in
                    guard let self else { return }
                    self.browser.presentOnTop(BookmarkEditViewController.wrap(BookmarkEditViewController(editing: node)))
                })
                editing.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    BookmarkStore.shared.remove(node)
                })
            }
        case .frequent:
            editing.append(UIAction(title: "Remove", image: UIImage(systemName: "minus.circle"), attributes: .destructive) { _ in
                Preferences.shared.startPageHiddenSites.append(BookmarkStore.key(url))
            })
        case .reading:
            if let entry = ReadingList.shared.sortedItems.first(where: { $0.url == url }) {
                editing.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    ReadingList.shared.remove(entry.id)
                })
            }
        }
        return UIMenu(children: [opening, sharing, editing].filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) })
    }

    // MARK: Reordering favorites

    /// Moves the favorite at `from` to `to` (indexes among the favorites shown) in the
    /// bookmarks, where the folder may also hold subfolders the page doesn't show.
    static func moveFavorite(from: Int, to: Int, in folder: BookmarkStore.Node, store: BookmarkStore) {
        let children = folder.children ?? []
        var order = children.filter { !$0.isFolder }
        guard order.indices.contains(from), order.indices.contains(to), from != to else { return }
        let node = order.remove(at: from)
        order.insert(node, at: to)
        // Insert before the favorite that now follows it (the end if none).
        let next = to + 1 < order.count ? order[to + 1] : nil
        let index = next.flatMap { next in children.firstIndex { $0 === next } } ?? children.count
        store.move(node, to: folder, index: index)
    }
}

// MARK: Collection view

extension StartPageController: UICollectionViewDelegateFlowLayout {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let url = dataSource.itemIdentifier(for: indexPath)?.site?.url else { return }
        open(url)
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        switch dataSource.sectionIdentifier(for: indexPath.section) {
        case .favorites, .frequent: CGSize(width: metrics.columnWidth, height: StartPageTileCell.height(metrics))
        case .reading: CGSize(width: readingColumns.width, height: StartPageReadingCell.height)
        case nil: .zero
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, insetForSectionAt section: Int) -> UIEdgeInsets {
        let right = collectionView.bounds.width - metrics.contentX - metrics.contentWidth - 0.5   // half a point of slack: whole rows
        let isLast = section == collectionView.numberOfSections - 1
        let bottom: CGFloat = isLast ? 24 : (metrics.regular ? 34 : 28)
        return UIEdgeInsets(top: 0, left: metrics.contentX, bottom: bottom, right: max(0, right))
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, minimumLineSpacingForSectionAt section: Int) -> CGFloat {
        switch dataSource.sectionIdentifier(for: section) {
        case .favorites, .frequent: metrics.rowSpacing
        case .reading: 4
        case nil: 0
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, minimumInteritemSpacingForSectionAt section: Int) -> CGFloat {
        dataSource.sectionIdentifier(for: section) == .reading ? readingColumns.spacing : 0
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> CGSize {
        // The first title sits 20 pt below the bar; the gap to the tiles is in the header.
        let titleHeight = ceil(StartPageHeaderView.font.lineHeight) + 2 + 10
        return CGSize(width: collectionView.bounds.width, height: titleHeight + (section == 0 ? 20 : 0))
    }

    // MARK: Menus

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1, let item = dataSource.itemIdentifier(for: indexPaths[0]), let url = item.site?.url,
              let menu = menu(for: item) else { return nil }
        return UIContextMenuConfiguration(identifier: url as NSURL, previewProvider: { [weak self] in
            let preview = StartPagePreviewController(url: url)
            preview.fit(in: self?.view.window?.bounds ?? UIScreen.main.bounds)
            return preview
        }, actionProvider: { _ in menu })
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        targetedPreview(at: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        targetedPreview(at: indexPath)
    }

    private func targetedPreview(at indexPath: IndexPath) -> UITargetedPreview? {
        switch collectionView.cellForItem(at: indexPath) {
        case let cell as StartPageTileCell: cell.targetedPreview()
        case let cell as StartPageReadingCell: cell.targetedPreview()
        default: nil
        }
    }

    /// Tapping the preview opens the page.
    func collectionView(_ collectionView: UICollectionView, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                        animator: UIContextMenuInteractionCommitAnimating) {
        guard let url = configuration.identifier as? URL else { return }
        animator.preferredCommitStyle = .pop
        animator.addCompletion { [weak self] in self?.open(url) }
    }
}

extension StartPageController: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let item = dataSource.itemIdentifier(for: indexPath), let site = item.site else { return [] }
        let provider = NSItemProvider(object: site.url as NSURL)
        provider.suggestedName = StartPageTileCell.title(for: site)
        let dragItem = UIDragItem(itemProvider: provider)
        dragItem.localObject = item
        return [dragItem]
    }

    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? StartPageTileCell else { return nil }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: cell.box.frame, cornerRadius: cell.box.radius)
        parameters.backgroundColor = .clear
        return parameters
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        KiteHaptics.selection()
    }

    /// Favorites reorder among themselves (Safari); nothing else drops on the page.
    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destination: IndexPath?) -> UICollectionViewDropProposal {
        guard let item = session.localDragSession?.items.first?.localObject as? Item, item.section == .favorites,
              favoriteNode(item) != nil,
              let destination, dataSource.sectionIdentifier(for: destination.section) == .favorites else {
            return UICollectionViewDropProposal(operation: .cancel)
        }
        return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        guard coordinator.proposal.operation == .move, let drop = coordinator.items.first, let source = drop.sourceIndexPath,
              var destination = coordinator.destinationIndexPath,
              let moving = dataSource.itemIdentifier(for: source), moving.section == .favorites else { return }
        var snapshot = dataSource.snapshot()
        let favorites = snapshot.itemIdentifiers(inSection: .favorites)
        destination.item = min(destination.item, favorites.count - 1)
        guard destination.item != source.item else { coordinator.drop(drop.dragItem, toItemAt: source); return }
        let target = favorites[destination.item]
        if destination.item > source.item { snapshot.moveItem(moving, afterItem: target) } else { snapshot.moveItem(moving, beforeItem: target) }
        dataSource.apply(snapshot, animatingDifferences: false)
        coordinator.drop(drop.dragItem, toItemAt: destination)
        if favoriteNode(moving) != nil {
            Self.moveFavorite(from: source.item, to: destination.item, in: BookmarkStore.shared.favorites, store: BookmarkStore.shared)
        }
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) {
        guard reloadAfterDrag else { return }
        reloadAfterDrag = false
        DispatchQueue.main.async { [weak self] in self?.reload(animated: true) }
    }
}

// MARK: Layout

/// Flow layout with whole rows and the last row left aligned (the plain flow layout spreads
/// a short last row across the width).
@MainActor
final class StartPageFlowLayout: UICollectionViewFlowLayout {
    weak var page: StartPageController?

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        super.layoutAttributesForElements(in: rect)?.map(aligned)
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        super.layoutAttributesForItem(at: indexPath).map(aligned)
    }

    private func aligned(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        guard attributes.representedElementCategory == .cell, let page,
              let columns = page.columns(in: attributes.indexPath.section) else { return attributes }
        let copy = attributes.copy() as! UICollectionViewLayoutAttributes
        let column = attributes.indexPath.item % columns.count
        copy.frame.origin.x = columns.x + CGFloat(column) * (columns.width + columns.spacing)
        return copy
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}

// MARK: Backdrop

/// The picture (aspect fill around its focus, `StartPageCrop`), a soft scrim for the text,
/// or the plain gradient. Plain views (not bare layers), so rotation and window resizing
/// animate them with everything else.
@MainActor
final class StartPageBackdropView: UIView {
    private final class GradientView: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var gradient: CAGradientLayer { layer as! CAGradientLayer }
    }

    private let plain = GradientView()
    private let picture = UIView()
    private let scrim = GradientView()
    private var imageSize: CGSize?
    private var crop = StartPageCrop.kite
    private var isPlain = false
    /// The picture was dropped on a memory warning (or never came): load it when shown again.
    private(set) var needsPicture = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        plain.isHidden = true
        picture.layer.contentsGravity = .resize
        picture.accessibilityIgnoresInvertColors = true
        scrim.gradient.locations = [0, 0.5, 1]
        for view in [plain, picture, scrim] { addSubview(view) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: StartPageBackdropView, _: UITraitCollection) in self.applyColors() }
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setPlain(_ plain: Bool) {
        isPlain = plain
        self.plain.isHidden = !plain
        picture.isHidden = plain
        scrim.isHidden = plain
        backgroundColor = plain ? Design.backdropBottom : Design.startPageNightSky
        if plain { picture.layer.contents = nil; imageSize = nil; needsPicture = false }
        applyColors()
    }

    func show(_ image: CGImage?, crop: StartPageCrop, animated: Bool) {
        guard !isPlain else { return }
        needsPicture = image == nil
        guard let image else { return }
        if picture.layer.contents as! CGImage? === image { return }
        picture.layer.contents = image
        imageSize = CGSize(width: image.width, height: image.height)
        self.crop = crop
        setNeedsLayout()
        layoutIfNeeded()
        guard animated else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.25
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        picture.layer.add(fade, forKey: "fade")
    }

    func dropPicture() {
        picture.layer.contents = nil
        imageSize = nil
        needsPicture = !isPlain
    }

    private func applyColors() {
        let traits = traitCollection
        plain.gradient.colors = [Design.backdropTop.resolvedColor(with: traits).cgColor, Design.backdropBottom.resolvedColor(with: traits).cgColor]
        // Darker at the top, where the titles and the status bar sit; a little dimmer overall
        // in dark mode.
        let dark = traits.userInterfaceStyle == .dark
        scrim.gradient.colors = [UIColor.black.withAlphaComponent(dark ? 0.42 : 0.28), UIColor.black.withAlphaComponent(dark ? 0.16 : 0.04),
                                 UIColor.black.withAlphaComponent(dark ? 0.16 : 0)].map(\.cgColor)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        plain.frame = bounds
        scrim.frame = bounds
        picture.frame = imageSize.map { crop.frame(image: $0, in: bounds.size) } ?? bounds
    }
}
