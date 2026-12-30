import UIKit

/// Safari's tab bar (iPad, under the toolbar): a track the selected tab is raised out of;
/// equal-width tabs that shrink, then scroll; favicon and title; ✕ on the selected tab and
/// on pointer hover; tabs grow in and shrink away as they open and close; drag to reorder,
/// to another window or out to a new window; drop links or text to open them; a context
/// menu per tab (`TabMenus`). Pinned tabs come first, icon only; a tab playing audio shows
/// a speaker (tap to mute or unmute). A collection view, so only the visible tabs have views (100+ tabs cost
/// nothing extra), and nothing runs while idle.
@MainActor
final class PadTabBar: UIView, UICollectionViewDelegate, UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    // Its height (the track's) comes from PadChrome.Metrics.

    unowned let browser: BrowserViewController
    private var store: TabStore { browser.store }
    private let layout = PadTabBarLayout()
    let collectionView: UICollectionView
    private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>!
    private let fadeMask = CAGradientLayer()
    private let track = UIView()

    init(browser: BrowserViewController) {
        self.browser = browser
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        layout.selectedIndex = { [weak self] in self?.selectedIndex }
        layout.pinnedCount = { [weak self] in self?.store.pinnedTabs.count ?? 0 }
        track.backgroundColor = Design.padTabTrack
        track.layer.cornerCurve = .continuous
        track.isUserInteractionEnabled = false
        addSubview(track)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.alwaysBounceHorizontal = false
        collectionView.delegate = self
        collectionView.dragDelegate = self
        collectionView.dropDelegate = self
        collectionView.dragInteractionEnabled = true
        collectionView.reorderingCadence = .immediate
        collectionView.accessibilityIdentifier = "tabBar"
        collectionView.register(PadTabCell.self, forCellWithReuseIdentifier: "tab")
        addSubview(collectionView)
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] view, indexPath, id in
            let cell = view.dequeueReusableCell(withReuseIdentifier: "tab", for: indexPath) as! PadTabCell
            self?.configure(cell, id: id, index: indexPath.item)
            return cell
        }
        let middleClick = UITapGestureRecognizer(target: self, action: #selector(middleClicked(_:)))
        middleClick.buttonMaskRequired = .button(3)
        middleClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        collectionView.addGestureRecognizer(middleClick)
        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        NotificationCenter.default.addObserver(self, selector: #selector(iconsUpdated), name: TabIcons.didUpdate, object: nil)
        reload(animated: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        track.frame = bounds
        track.layer.cornerRadius = bounds.height / 2
        if collectionView.frame != bounds {
            collectionView.frame = bounds
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            revealSelected(animated: false)
        }
        updateFade()
    }

    // MARK: Data

    private var selectedIndex: Int? {
        guard let selected = store.selected else { return nil }
        return dataSource?.indexPath(for: selected.id)?.item
    }

    /// Store structure changed (tabs added, closed, moved, private mode).
    func reload(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(store.visibleTabs.map(\.id))
        let animate = animated && window != nil && snapshot.numberOfItems < 300
        // Inside a spring: the collection view's insert / delete animation takes its timing
        // (neighbours slide and settle their widths together with the new tab growing in).
        // Pinning changes widths without changing the items: the layout is invalidated too.
        PadMotion.animate(PadMotion.layout, animated: animate, in: self) {
            self.dataSource.apply(snapshot, animatingDifferences: animate) { [weak self] in
                self?.refreshVisibleCells()
                self?.revealSelected(animated: animate)
            }
            self.layout.invalidateLayout()
            if animate { self.collectionView.layoutIfNeeded() }
        }
    }

    /// Another tab is selected: the selected tab widens (when tabs are narrow) and is
    /// scrolled into view.
    func selectionChanged() {
        let animate = window != nil
        PadMotion.animate(PadMotion.layout, animated: animate, in: self) {
            self.layout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
            self.refreshVisibleCells()
        }
        revealSelected(animated: animate)
    }

    /// One tab's title, icon or URL changed: only its cell (if on screen) is updated.
    func tabChanged(_ tab: Tab, _ change: Tab.Change) {
        switch change {
        case .title, .favicon, .url, .loading, .audio: break
        default: return
        }
        guard let indexPath = dataSource.indexPath(for: tab.id),
              let cell = collectionView.cellForItem(at: indexPath) as? PadTabCell else { return }
        configure(cell, id: tab.id, index: indexPath.item)
    }

    private func configure(_ cell: PadTabCell, id: UUID, index: Int) {
        guard let tab = store.tab(id: id) else { return }
        let selected = store.selected === tab
        let count = collectionView.numberOfItems(inSection: 0)
        let nextIsSelected = selectedIndex == index + 1
        cell.configure(tab: tab, selected: selected, showsSeparator: !selected && !nextIsSelected && index < count - 1)
        cell.onClose = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.store.close(tab)
        }
        cell.onAudio = { [weak tab] in
            guard let tab else { return }
            tab.setMuted(!tab.isMuted)
        }
    }

    private func refreshVisibleCells() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? PadTabCell,
                  let id = dataSource.itemIdentifier(for: indexPath) else { continue }
            configure(cell, id: id, index: indexPath.item)
        }
    }

    @objc private func iconsUpdated() { refreshVisibleCells() }

    private func revealSelected(animated: Bool) {
        guard let index = selectedIndex, collectionView.bounds.width > 0 else { return }
        let geometry = PadTabGeometry(metrics: layout.metrics, count: collectionView.numberOfItems(inSection: 0),
                                      pinned: store.pinnedTabs.count, selected: index, available: collectionView.bounds.width)
        if let offset = geometry.offsetToReveal(index, available: collectionView.bounds.width, currentOffset: collectionView.contentOffset.x) {
            collectionView.setContentOffset(CGPoint(x: offset, y: 0), animated: animated)
        }
    }

    // MARK: Edge fades (only when the bar scrolls)

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade() }

    private func updateFade() {
        let width = collectionView.bounds.width
        let content = collectionView.contentSize.width
        guard content > width + 1, width > 0 else {
            if collectionView.layer.mask != nil { collectionView.layer.mask = nil }
            return
        }
        let offset = collectionView.contentOffset.x
        let fade: CGFloat = 20 / width
        let leading = offset > 1, trailing = offset < content - width - 1
        let clear = UIColor.clear.cgColor, opaque = UIColor.black.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = CGRect(origin: CGPoint(x: offset, y: 0), size: collectionView.bounds.size)
        fadeMask.colors = [leading ? clear : opaque, opaque, opaque, trailing ? clear : opaque]
        fadeMask.locations = [0, NSNumber(value: Double(fade)), NSNumber(value: Double(1 - fade)), 1]
        CATransaction.commit()
        if collectionView.layer.mask !== fadeMask { collectionView.layer.mask = fadeMask }
    }

    // MARK: Selection

    private func tab(at indexPath: IndexPath) -> Tab? {
        dataSource.itemIdentifier(for: indexPath).flatMap { store.tab(id: $0) }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let tab = tab(at: indexPath) else { return }
        if store.selected !== tab { store.select(tab) }
    }

    @objc private func middleClicked(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point), let tab = tab(at: indexPath) else { return }
        store.close(tab)
    }

    // MARK: Context menu

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let tab = tab(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: tab.id as NSUUID, previewProvider: nil) { [weak self] _ in
            self?.menu(for: tab)
        }
    }

    func collectionView(_ collectionView: UICollectionView,
                        contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        preview(at: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView,
                        contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        preview(at: indexPath)
    }

    private func preview(at indexPath: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? PadTabCell else { return nil }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = cell.pillPath
        parameters.backgroundColor = Design.tileFill
        return UITargetedPreview(view: cell, parameters: parameters)
    }

    func menu(for tab: Tab) -> UIMenu {
        TabMenus.menu(for: tab, in: browser, includeReload: true, closeToRight: true)
    }

    // MARK: Drag

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession,
                        at indexPath: IndexPath) -> [UIDragItem] {
        guard let tab = tab(at: indexPath) else { return [] }
        let provider = NSItemProvider()
        if let url = tab.url, !tab.isBlank { provider.registerObject(url as NSURL, visibility: .all) }
        if UIApplication.shared.supportsMultipleScenes {
            // Dropped outside every window: iPadOS opens a new window with this activity.
            provider.registerObject(WindowActivity.activity(moving: tab), visibility: .all)
        }
        provider.suggestedName = tab.title.isEmpty ? tab.displayHost : tab.title
        let item = UIDragItem(itemProvider: provider)
        item.localObject = tab
        return [item]
    }

    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? PadTabCell else { return nil }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = cell.pillPath
        parameters.backgroundColor = Design.tileFill
        return parameters
    }

    func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        false
    }

    // MARK: Drop

    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
        Self.localTab(session) != nil || session.canLoadObjects(ofClass: NSURL.self) || session.canLoadObjects(ofClass: NSString.self)
    }

    private static func localTab(_ session: UIDropSession) -> Tab? {
        session.localDragSession?.items.first?.localObject as? Tab
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        if Self.localTab(session) != nil {
            return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
        }
        return UICollectionViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath)
    }

    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let count = store.visibleTabs.count
        let destination = coordinator.destinationIndexPath?.item ?? count
        for item in coordinator.items {
            if let tab = item.dragItem.localObject as? Tab {
                if tab.store === store, store.isVisible(tab) {
                    // Dropped among pinned tabs pins, among the others unpins.
                    let pinned = store.pinnedTabs.filter { $0 !== tab }.count
                    let toPinned = destination < pinned || (tab.isPinned && destination == pinned)
                    if toPinned != tab.isPinned { store.setPinned(tab, toPinned) }
                    store.move(tab, to: min(destination, count - 1))
                    store.select(tab)
                } else if let source = tab.store {
                    WindowActivity.transfer(tab, from: source, to: store, at: destination)
                }
                if let indexPath = dataSource.indexPath(for: tab.id) {
                    coordinator.drop(item.dragItem, toItemAt: indexPath)
                }
                continue
            }
            let provider = item.dragItem.itemProvider
            if provider.canLoadObject(ofClass: NSURL.self) {
                _ = provider.loadObject(ofClass: NSURL.self) { [weak self] object, _ in
                    guard let url = object as? URL else { return }
                    DispatchQueue.main.async { self?.openDropped(url, at: destination) }
                }
            } else if provider.canLoadObject(ofClass: NSString.self) {
                _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                    guard let text = object as? String else { return }
                    DispatchQueue.main.async {
                        if let url = AddressInput.url(for: text) { self?.openDropped(url, at: destination) }
                    }
                }
            }
        }
    }

    private func openDropped(_ url: URL, at index: Int) {
        let tab = store.open(url, select: false)
        store.move(tab, to: index)
        store.select(tab)
    }
}

// MARK: - Layout

/// Lays the tabs out in one row with `TabBarMetrics` widths. Attributes are computed
/// arithmetically for the visible range only.
final class PadTabBarLayout: UICollectionViewLayout {
    var metrics = TabBarMetrics()
    var selectedIndex: () -> Int? = { nil }
    var pinnedCount: () -> Int = { 0 }
    private var geometry = PadTabGeometry.empty
    private var height: CGFloat = 0
    private var lastWidth: CGFloat = 0
    /// The geometry before the last `prepare` (where a closing tab was).
    private var previous = PadTabGeometry.empty

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        previous = geometry
        let count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        lastWidth = collectionView.bounds.width
        height = collectionView.bounds.height
        geometry = PadTabGeometry(metrics: metrics, count: count, pinned: pinnedCount(), selected: selectedIndex(), available: lastWidth)
    }

    override var collectionViewContentSize: CGSize { CGSize(width: geometry.content, height: height) }

    private func frame(at index: Int) -> CGRect {
        let (x, width) = geometry.frame(at: index)
        return CGRect(x: x, y: 0, width: width, height: height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard geometry.count > 0 else { return [] }
        let first = geometry.index(at: max(0, rect.minX)), last = geometry.index(at: rect.maxX)
        guard first <= last else { return [] }
        return (first...last).map { attributes(at: $0) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < geometry.count else { return nil }
        return attributes(at: indexPath.item)
    }

    private func attributes(at index: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attributes.frame = frame(at: index)
        return attributes
    }

    // Opening and closing: the tab grows in from its slot and shrinks away (Reduce Motion:
    // it fades), while the others slide to their new places.
    private var inserted: Set<IndexPath> = []
    private var deleted: Set<IndexPath> = []

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        inserted = Set(updateItems.compactMap { $0.updateAction == .insert ? $0.indexPathAfterUpdate : nil })
        deleted = Set(updateItems.compactMap { $0.updateAction == .delete ? $0.indexPathBeforeUpdate : nil })
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        inserted = []
        deleted = []
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        guard inserted.contains(itemIndexPath), let attributes = attributes ?? layoutAttributesForItem(at: itemIndexPath)?.copy()
                as? UICollectionViewLayoutAttributes else { return attributes }
        attributes.alpha = 0
        attributes.transform = PadMotion.entering(scale: 0.6)
        return attributes
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let base = super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        guard deleted.contains(itemIndexPath), itemIndexPath.item < previous.count else { return base }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: itemIndexPath)
        let (x, width) = previous.frame(at: itemIndexPath.item)
        attributes.frame = CGRect(x: x, y: 0, width: width, height: height)
        attributes.alpha = 0
        attributes.transform = PadMotion.entering(scale: 0.6)
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != lastWidth || newBounds.height != height
    }
}

// MARK: - Cell

/// One tab: the raised capsule when selected, a soft fill under the pointer, otherwise
/// just the icon and title on the track with a short divider to the next tab.
@MainActor
final class PadTabCell: UICollectionViewCell, UIPointerInteractionDelegate {
    private let pill = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    /// Made when first shown (the selected or hovered tab; a tab playing audio): most tabs
    /// never need them, and two system buttons per cell were a fifth of the bar's launch cost.
    private var closeButton: UIButton?
    private var audioButton: UIButton?
    private let separator = UIView()
    var onClose: (() -> Void)?
    var onAudio: (() -> Void)?
    private var isPinned = false
    private var isTabSelected = false
    private var isHovered = false { didSet { if isHovered != oldValue { updateState(animated: true) } } }

    static let pillInset: CGFloat = 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.layer.cornerCurve = .continuous
        pill.layer.borderWidth = 0.5
        pill.layer.shadowRadius = 2
        pill.layer.shadowOffset = CGSize(width: 0, height: 1)
        pill.isUserInteractionEnabled = false
        contentView.addSubview(pill)

        separator.backgroundColor = Design.hairline
        contentView.addSubview(separator)

        iconView.contentMode = .scaleAspectFit
        iconView.layer.cornerRadius = 3.5
        iconView.layer.cornerCurve = .continuous
        iconView.clipsToBounds = true
        contentView.addSubview(iconView)

        titleLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14, weight: .medium), maximumPointSize: 18)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)

        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        addInteraction(UIPointerInteraction(delegate: self))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: PadTabCell, _: UITraitCollection) in
            self.updateColors()
        }
        isAccessibilityElement = true
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in self?.onClose?(); return true }]
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let closeImage = Design.symbol("xmark", size: 10, weight: .bold)

    private func makeCloseButton() -> UIButton {
        if let closeButton { return closeButton }
        let button = UIButton(type: .system)
        button.setImage(Self.closeImage, for: .normal)
        button.tintColor = Design.textSecondary
        button.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        button.isPointerInteractionEnabled = true
        button.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .highlight(UITargetedPreview(view: button)), shape: .roundedRect(button.frame, radius: button.bounds.height / 2))
        }
        button.accessibilityLabel = "Close Tab"
        button.alpha = 0
        contentView.addSubview(button)
        closeButton = button
        return button
    }

    private func makeAudioButton() -> UIButton {
        if let audioButton { return audioButton }
        let button = UIButton(type: .system)
        button.tintColor = Design.textSecondary
        button.accessibilityIdentifier = "tabAudio"
        button.addAction(UIAction { [weak self] _ in self?.onAudio?() }, for: .primaryActionTriggered)
        button.isPointerInteractionEnabled = true
        contentView.addSubview(button)
        audioButton = button
        return button
    }

    private var pillFrame: CGRect { bounds.insetBy(dx: Self.pillInset, dy: Self.pillInset) }
    var pillPath: UIBezierPath { UIBezierPath(roundedRect: pillFrame, cornerRadius: pillFrame.height / 2) }

    func configure(tab: Tab, selected: Bool, showsSeparator: Bool) {
        isTabSelected = selected
        isPinned = tab.isPinned
        let title = tab.title.isEmpty ? (tab.isBlank ? "New Tab" : tab.displayHost) : tab.title
        titleLabel.text = title
        iconView.image = TabIcons.icon(for: tab)
        iconView.tintColor = Design.textSecondary
        separator.isHidden = !showsSeparator
        if let symbol = tab.audioSymbol {
            let audioButton = makeAudioButton()
            audioButton.setImage(Design.symbol(symbol, size: isPinned ? 9 : 12, weight: .semibold), for: .normal)
            audioButton.isHidden = false
            audioButton.accessibilityLabel = tab.isMuted ? "Unmute Tab" : "Mute Tab"
        } else {
            audioButton?.isHidden = true
        }
        accessibilityLabel = title
        accessibilityValue = [tab.isPinned ? "Pinned" : nil, tab.isBlank ? nil : tab.displayHost,
                              tab.isMuted ? "Muted" : (tab.isAudible ? "Playing audio" : nil)].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = selected ? [.button, .selected] : .button
        accessibilityIdentifier = tab.isPinned ? "pinnedTab" : "tab"
        var actions = [UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in self?.onClose?(); return true }]
        if tab.audioSymbol != nil {
            actions.append(UIAccessibilityCustomAction(name: tab.isMuted ? "Unmute Tab" : "Mute Tab") { [weak self] _ in self?.onAudio?(); return true })
        }
        accessibilityCustomActions = actions
        updateState(animated: false)
    }

    /// Layer colors are CGColors: resolved again when the appearance changes.
    private func updateColors() {
        pill.layer.shadowColor = Design.tabShadow.resolvedColor(with: traitCollection).cgColor
        pill.layer.borderColor = (isTabSelected ? Design.tileStroke : UIColor.clear).resolvedColor(with: traitCollection).cgColor
    }

    private func updateState(animated: Bool) {
        // Pinned tabs never show ✕ (Safari: close from the menu).
        let showsClose = !isPinned && (isTabSelected || isHovered)
        if showsClose && closeButton == nil {
            // In place before it fades in (no flight from a zero frame).
            UIView.performWithoutAnimation {
                _ = makeCloseButton()
                setNeedsLayout()
                layoutIfNeeded()
            }
        }
        let change = {
            if self.isTabSelected {
                self.pill.backgroundColor = Design.tabSelectedFill
                self.pill.layer.shadowOpacity = 1
            } else {
                self.pill.backgroundColor = self.isHovered ? Design.padTabHover : .clear
                self.pill.layer.shadowOpacity = 0
            }
            self.titleLabel.textColor = self.isTabSelected ? Design.textPrimary : Design.textSecondary
            self.closeButton?.alpha = showsClose ? 1 : 0
            self.separator.alpha = self.isHovered ? 0 : 1
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
        updateColors()
        if animated { UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: change) }
        else { UIView.performWithoutAnimation(change) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pillFrame = self.pillFrame
        pill.frame = pillFrame
        pill.layer.cornerRadius = pillFrame.height / 2
        pill.layer.shadowPath = UIBezierPath(roundedRect: pill.bounds, cornerRadius: pillFrame.height / 2).cgPath
        let scale = window?.screen.scale ?? 2
        separator.frame = CGRect(x: bounds.width - 1 / scale, y: (bounds.height - 16) / 2, width: 1 / scale, height: 16)
        let showsClose = (closeButton?.alpha ?? 0) > 0
        let closeSize: CGFloat = 26
        if let closeButton {
            closeButton.frame = CGRect(x: pillFrame.minX + 4, y: (bounds.height - closeSize) / 2, width: closeSize, height: closeSize)
            closeButton.isUserInteractionEnabled = showsClose
        }
        if isPinned {
            // Icon only, a small speaker in the corner while it plays.
            titleLabel.isHidden = true
            iconView.frame = CGRect(x: (bounds.width - 16) / 2, y: (bounds.height - 16) / 2, width: 16, height: 16)
            audioButton?.frame = CGRect(x: bounds.width - 22, y: 0, width: 20, height: 20)
            return
        }
        // The speaker sits at the trailing end (Safari), a 28 pt target.
        let audio: CGFloat = (audioButton?.isHidden ?? true) ? 0 : 24
        audioButton?.frame = CGRect(x: pillFrame.maxX - 6 - 26, y: (bounds.height - 28) / 2, width: 28, height: 28)
        // Icon + title centered in the tab (clear of the ✕ when it shows), truncated when narrow.
        let side: CGFloat = max(showsClose ? 34 : 14, audio > 0 ? 14 + audio : 0)
        let available = max(0, bounds.width - 2 * side)
        let iconSize: CGFloat = 16, gap: CGFloat = 7
        let titleWidth = min(ceil(titleLabel.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: bounds.height)).width),
                             max(0, available - iconSize - gap))
        let groupWidth = iconSize + gap + titleWidth
        let x = side + max(0, (available - groupWidth) / 2)
        iconView.frame = CGRect(x: x, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        titleLabel.frame = CGRect(x: iconView.frame.maxX + gap, y: 0, width: titleWidth, height: bounds.height)
        // Very narrow tabs: the icon alone.
        titleLabel.isHidden = titleWidth < 24
        if titleLabel.isHidden { iconView.center.x = bounds.midX }
    }

    @objc private func closeTapped() { onClose?() }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        switch gesture.state {
        case .began, .changed: isHovered = true
        default: isHovered = false
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        onClose = nil
        onAudio = nil
    }

    /// The pointer takes the tab's shape (no lift: the hover fill shows it).
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = pillPath
        return UIPointerStyle(effect: .hover(UITargetedPreview(view: self, parameters: parameters), preferredTintMode: .none,
                                             prefersShadow: false, prefersScaledContent: false))
    }
}

extension Design {
    /// The selected tab's raised capsule on the tab bar's track.
    static let tabSelectedFill = dynamic(rgb(0xFFFFFF), rgb(0x4A4D5C, 0.9))
    static let tabShadow = dynamic(rgb(0x1B1C24, 0.10), rgb(0x000000, 0.30))
}
