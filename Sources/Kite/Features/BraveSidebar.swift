import AppKit

/// The side panel: an icon rail docked left of the page with Bookmarks, Reading
/// list and History panels. Only Arc has it (inside the page card, beside Arc's
/// own tab sidebar); Brave has no sidebar at all, so there the same
/// commands open the Bookmarks (with its Reading list section) or History page.
/// Native and lazy: a window's sidebar is built the first time it is shown, and
/// its lists load only while visible.
@MainActor
enum BraveSidebar {
    enum Panel: String, CaseIterable {
        case bookmarks, readingList, history
        var title: String {
            switch self {
            case .bookmarks: "Bookmarks"
            case .readingList: "Reading List"
            case .history: "History"
            }
        }
        var symbol: String {
            switch self {
            case .bookmarks: "bookmark"
            case .readingList: "eyeglasses"
            case .history: "clock.arrow.circlepath"
            }
        }
    }

    private static let views = NSMapTable<BrowserWindowController, SidebarView>.weakToStrongObjects()
    private static var observing = false

    static var lastPanel: Panel? {
        get {
            let raw = UserDefaults.standard.string(forKey: "braveSidebarPanel") ?? Panel.bookmarks.rawValue
            return raw == "none" ? nil : Panel(rawValue: raw)
        }
        set { UserDefaults.standard.set(newValue?.rawValue ?? "none", forKey: "braveSidebarPanel") }
    }

    /// Only the sidebar preset (Arc) has a side panel.
    static var isAvailable: Bool { Preferences.shared.interface.isSidebarStyle }

    static func isVisible(controller: BrowserWindowController) -> Bool {
        guard isAvailable else { return false }
        return controller.webContainer.sidePanel is SidebarView
    }

    /// View ▸ Show Side Panel (Arc).
    static func toggle(controller: BrowserWindowController) {
        guard isAvailable else { return }
        if isVisible(controller: controller) { hide(controller: controller) } else { show(lastPanel, controller: controller) }
    }

    /// Shows `panel`; without a side panel (Brave) opens its page instead.
    static func show(_ panel: Panel?, controller: BrowserWindowController) {
        guard isAvailable else {
            switch panel {
            case .bookmarks: controller.openInternal("bookmarks")
            case .readingList: controller.openInternal("bookmarks", query: "id=\(readingListID)")
            case .history: controller.openInternal("history")
            case nil: break
            }
            return
        }
        startObserving()
        let view = views.object(forKey: controller) ?? SidebarView(controller: controller)
        views.setObject(view, forKey: controller)
        view.select(panel)
        if controller.webContainer.sidePanel !== view { controller.webContainer.sidePanel = view }
    }

    /// The Bookmarks page's pseudo-folder for the reading list.
    static let readingListID = "reading-list"

    /// Removes a side panel left over from before a switch away from Arc.
    static func removeIfUnavailable(controller: BrowserWindowController) {
        if !isAvailable, controller.webContainer.sidePanel is SidebarView { controller.webContainer.sidePanel = nil }
    }

    static func hide(controller: BrowserWindowController) {
        guard isAvailable else { return }
        if controller.webContainer.sidePanel is SidebarView {
            controller.webContainer.sidePanel = nil
        }
    }

    /// The window's chrome changed: an open sidebar re-lays out for it.
    static func restyle(controller: BrowserWindowController) {
        guard let view = views.object(forKey: controller), isVisible(controller: controller) else { return }
        view.select(view.panel)
        view.needsDisplay = true
    }

    /// Adds the selected tab to the reading list (and shows it briefly in the sidebar if open).
    static func addCurrentPage(controller: BrowserWindowController) {
        guard let tab = controller.targetTab, let url = tab.url ?? tab.webView?.url else { NSSound.beep(); return }
        ReadingList.shared.add(url: url, title: tab.title)
    }

    private static func startObserving() {
        guard !observing else { return }
        observing = true
        let reloadAll: @MainActor (Panel) -> Void = { panel in
            for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
                if let view = views.object(forKey: controller), view.panel == panel, isVisible(controller: controller) { view.reloadSoon() }
            }
        }
        BookmarkStore.shared.onChange.append { reloadAll(.bookmarks) }
        ReadingList.shared.onChange.append { reloadAll(.readingList) }
    }
}

// MARK: - View

@MainActor
final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    private weak var controller: BrowserWindowController?
    private(set) var panel: BraveSidebar.Panel?
    private var railButtons: [BraveSidebar.Panel: IconButton] = [:]
    private let addButton = IconButton(symbol: "plus", size: 32, pointSize: 15, label: "Add current page to reading list")
    private let header = NSView()
    private let titleLabel = makeLabel("", size: 15, weight: .semibold)
    private let closeButton = IconButton(symbol: "xmark", size: 26, pointSize: 12, label: "Close panel")
    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private let outline = SidebarOutlineView()
    private let empty = makeLabel("", size: 13, color: .secondaryLabelColor, lines: 3)
    private let addPage = PillButton("Add current page", style: .outlined)
    private var nodes: [SidebarNode] = []
    private var reloadPending = false

    static let railWidth: CGFloat = 44
    static let panelWidth: CGFloat = 300

    init(controller: BrowserWindowController) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: Self.railWidth, height: 400))
        wantsLayer = true
        for panel in BraveSidebar.Panel.allCases {
            let button = IconButton(symbol: panel.symbol, size: 32, pointSize: 16, label: panel.title)
            button.onClick = { [weak self] in self?.railClicked(panel) }
            railButtons[panel] = button
            addSubview(button)
        }
        addButton.onClick = { [weak self] in
            guard let controller = self?.controller else { return }
            BraveSidebar.addCurrentPage(controller: controller)
            BraveSidebar.show(.readingList, controller: controller)
        }
        addSubview(addButton)

        titleLabel.lineBreakMode = .byTruncatingTail
        header.addSubview(titleLabel)
        closeButton.onClick = { [weak self] in self?.select(nil) }
        header.addSubview(closeButton)
        addSubview(header)

        search.placeholderString = "Search"
        search.delegate = self
        search.sendsSearchStringImmediately = false
        search.target = self
        search.action = #selector(searchChanged)
        search.controlSize = .regular
        addSubview(search)

        addPage.onClick = { [weak self] in
            guard let controller = self?.controller else { return }
            BraveSidebar.addCurrentPage(controller: controller)
        }
        addSubview(addPage)

        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowSizeStyle = .custom
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 14
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.selectionHighlightStyle = .none
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.menuProvider = { [weak self] row in self?.menu(forRow: row) }
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)
        empty.alignment = .center
        empty.isHidden = true
        addSubview(empty)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = cg(PanelColors.background)
    }

    private var railWidth: CGFloat { Self.railWidth }

    // MARK: Layout

    override func layout() {
        super.layout()
        var y: CGFloat = 10
        for panel in BraveSidebar.Panel.allCases {
            railButtons[panel]?.frame = NSRect(x: 6, y: y, width: 32, height: 32)
            y += 38
        }
        addButton.frame = NSRect(x: 6, y: bounds.height - 42, width: 32, height: 32)
        let x = Self.railWidth + 1
        let width = max(0, bounds.width - x)
        let showPanel = panel != nil
        for view in [header, search, scroll, empty, addPage] as [NSView] { view.isHidden = !showPanel }
        guard let panel else { return }
        header.frame = NSRect(x: x, y: 0, width: width, height: 48)
        titleLabel.frame = NSRect(x: 14, y: 15, width: width - 60, height: 20)
        closeButton.frame = NSRect(x: width - 36, y: 11, width: 26, height: 26)
        var top: CGFloat = 50
        search.isHidden = panel == .readingList
        addPage.isHidden = panel != .readingList
        if panel == .readingList {
            addPage.frame = NSRect(x: x + 12, y: top, width: width - 24, height: 30)
            top += 40
        } else {
            search.frame = NSRect(x: x + 12, y: top, width: width - 24, height: 28)
            top += 38
        }
        scroll.frame = NSRect(x: x, y: top, width: width, height: max(0, bounds.height - top))
        empty.isHidden = !nodes.isEmpty
        empty.frame = NSRect(x: x + 16, y: top + 40, width: width - 32, height: 40)
        outline.tableColumns.first?.width = width - 4
    }

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateDividers() }

    private let railDivider = CALayer()
    private let panelDivider = CALayer()
    private func updateDividers() {
        withoutAnimation {
            if railDivider.superlayer == nil { layer?.addSublayer(railDivider); layer?.addSublayer(panelDivider) }
            railDivider.backgroundColor = cg(PanelColors.divider)
            panelDivider.backgroundColor = cg(PanelColors.divider)
            railDivider.frame = CGRect(x: railWidth, y: 0, width: 1, height: bounds.height)
            panelDivider.frame = CGRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
            railDivider.isHidden = panel == nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDividers()
    }

    // MARK: Panels

    func select(_ panel: BraveSidebar.Panel?) {
        self.panel = panel
        BraveSidebar.lastPanel = panel
        for (key, button) in railButtons {
            button.tint = key == panel ? BraveTheme.iconInteractive : BraveTheme.icon
        }
        titleLabel.stringValue = panel?.title ?? ""
        search.stringValue = ""
        frame.size.width = panel == nil ? railWidth : railWidth + 1 + Self.panelWidth
        superview?.needsLayout = true
        needsLayout = true
        updateDividers()
        reload()
    }

    private func railClicked(_ clicked: BraveSidebar.Panel) {
        select(clicked == panel ? nil : clicked)
    }

    @objc private func searchChanged() { reload() }
    func controlTextDidChange(_ obj: Notification) { reloadSoon() }

    func reloadSoon() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.reloadPending = false
            self?.reload()
        }
    }

    private func reload() {
        guard let panel else { nodes = []; outline.reloadData(); return }
        let query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        switch panel {
        case .bookmarks:
            nodes = bookmarkNodes(query: query)
            show(nodes, emptyText: query.isEmpty ? "No bookmarks yet" : "No matching bookmarks")
            if query.isEmpty { for node in nodes where node.children != nil { outline.expandItem(node) } }
            else { outline.expandItem(nil, expandChildren: true) }
        case .readingList:
            let list = ReadingList.shared
            var result: [SidebarNode] = []
            if !list.unread.isEmpty {
                result.append(.header("Unread"))
                result += list.unread.map(Self.readingNode)
            }
            if !list.readItems.isEmpty {
                result.append(.header("Read"))
                result += list.readItems.map(Self.readingNode)
            }
            nodes = result
            show(nodes, emptyText: "Pages you add appear here.\nRead them later, even offline.")
        case .history:
            HistoryStore.shared.list(query: query, limit: 200, offset: 0) { entries in
                let rows = entries.map { ($0.url, $0.title, $0.lastVisit) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        guard let self, self.panel == .history else { return }
                        var result: [SidebarNode] = []
                        var lastDay: String?
                        for (url, title, date) in rows {
                            let day = Self.dayTitle(date)
                            if day != lastDay { result.append(.header(day)); lastDay = day }
                            let node = SidebarNode(title: title.isEmpty ? (url.host ?? url.absoluteString) : title,
                                                   subtitle: Self.timeFormatter.string(from: date), url: url)
                            node.payload = url.absoluteString
                            result.append(node)
                        }
                        self.nodes = result
                        self.show(result, emptyText: query.isEmpty ? "No history yet" : "No matching history")
                    }
                }
            }
        }
    }

    private func show(_ nodes: [SidebarNode], emptyText: String) {
        outline.reloadData()
        empty.stringValue = emptyText
        empty.isHidden = !nodes.isEmpty
        needsLayout = true
    }

    private func bookmarkNodes(query: String) -> [SidebarNode] {
        func convert(_ node: BookmarkStore.Node) -> SidebarNode? {
            if node.isFolder {
                let children = (node.children ?? []).compactMap(convert)
                if !query.isEmpty && children.isEmpty { return nil }
                let folder = SidebarNode(title: node.title, subtitle: "", url: nil)
                folder.children = children
                folder.payload = node
                return folder
            }
            guard let url = node.url else { return nil }
            if !query.isEmpty && !node.title.lowercased().contains(query) && !url.absoluteString.lowercased().contains(query) {
                return nil
            }
            let item = SidebarNode(title: node.title, subtitle: displayHost(url), url: url)
            item.payload = node
            return item
        }
        let store = BookmarkStore.shared
        return [store.bar, store.other].compactMap(convert).filter { !($0.children?.isEmpty ?? true) || query.isEmpty }
    }

    private static func readingNode(_ item: ReadingList.Item) -> SidebarNode {
        let node = SidebarNode(title: item.title, subtitle: displayHost(item.url), url: item.url)
        node.payload = item.id
        node.dimmed = item.read
        return node
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private static func dayTitle(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
    }

    // MARK: Actions

    @objc private func rowClicked() {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? SidebarNode else { return }
        if node.children != nil {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            return
        }
        guard let url = node.url else { return }
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        open(node, url: url, newTab: flags.contains(.command))
    }

    private func open(_ node: SidebarNode, url: URL, newTab: Bool) {
        if panel == .readingList, let id = node.payload as? UUID { ReadingList.shared.setRead(id, true) }
        controller?.open(url, newTab: newTab)
    }

    private func menu(forRow row: Int) -> NSMenu? {
        guard row >= 0, let node = outline.item(atRow: row) as? SidebarNode, !node.isHeader else { return nil }
        let menu = NSMenu()
        if let url = node.url {
            menu.addItem(ClosureMenuItem("Open in New Tab") { [weak self] in self?.open(node, url: url, newTab: true) })
            menu.addItem(ClosureMenuItem("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            })
            menu.addItem(.separator())
        }
        switch panel {
        case .bookmarks:
            if let bookmark = node.payload as? BookmarkStore.Node,
               bookmark !== BookmarkStore.shared.bar, bookmark !== BookmarkStore.shared.other {
                menu.addItem(ClosureMenuItem("Delete") { BookmarkStore.shared.remove(bookmark) })
            }
        case .readingList:
            if let id = node.payload as? UUID {
                menu.addItem(ClosureMenuItem(node.dimmed ? "Mark as Unread" : "Mark as Read") {
                    ReadingList.shared.setRead(id, !node.dimmed)
                })
                menu.addItem(ClosureMenuItem("Remove") { ReadingList.shared.remove(id) })
            }
        case .history:
            if let url = node.payload as? String {
                menu.addItem(ClosureMenuItem("Remove from History") { [weak self] in
                    HistoryStore.shared.delete(url: url)
                    self?.reloadSoon()
                })
            }
        case nil: break
        }
        return menu.items.isEmpty ? nil : menu
    }

    // MARK: Outline data

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else { return nodes.count }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else { return nodes[index] }
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarNode)?.children != nil
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? SidebarNode else { return 32 }
        if node.isHeader { return 28 }
        return node.children != nil || node.subtitle.isEmpty ? 30 : 40
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        let cell = SidebarCell()
        cell.configure(node)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { SidebarRowView() }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { false }
}

/// One row of a sidebar list.
@MainActor
final class SidebarNode: NSObject {
    let title: String
    let subtitle: String
    let url: URL?
    var children: [SidebarNode]?
    var isHeader = false
    var dimmed = false
    var payload: Any?

    init(title: String, subtitle: String, url: URL?) {
        self.title = title
        self.subtitle = subtitle
        self.url = url
    }

    static func header(_ title: String) -> SidebarNode {
        let node = SidebarNode(title: title, subtitle: "", url: nil)
        node.isHeader = true
        return node
    }
}

private final class SidebarOutlineView: NSOutlineView {
    var menuProvider: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

private final class SidebarRowView: NSTableRowView {
    private var hovered = false
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func drawBackground(in dirtyRect: NSRect) {
        guard hovered, !(((subviews.first as? SidebarCell)?.isHeader) ?? false) else { return }
        PanelColors.rowHover.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 6, yRadius: 6).fill()
    }
}

private final class SidebarCell: NSTableCellView {
    private let icon = PassiveImageView()
    private let title = PassiveLabel(labelWithString: "")
    private let subtitle = PassiveLabel(labelWithString: "")
    private(set) var isHeader = false

    init() {
        super.init(frame: .zero)
        icon.imageScaling = .scaleProportionallyDown
        title.lineBreakMode = .byTruncatingTail
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        for view in [icon, title, subtitle] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ node: SidebarNode) {
        isHeader = node.isHeader
        title.stringValue = node.title
        subtitle.stringValue = node.subtitle
        if node.isHeader {
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
            icon.image = nil
            subtitle.isHidden = true
        } else if node.children != nil {
            title.font = .systemFont(ofSize: 13, weight: .medium)
            title.textColor = .labelColor
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = BraveTheme.icon
            subtitle.isHidden = true
        } else {
            title.font = .systemFont(ofSize: 13)
            title.textColor = node.dimmed ? .secondaryLabelColor : .labelColor
            icon.image = AppMenu.menuFavicon(node.url)
            icon.contentTintColor = BraveTheme.icon
            subtitle.isHidden = node.subtitle.isEmpty
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        if isHeader {
            title.frame = NSRect(x: 8, y: (h - 16) / 2, width: bounds.width - 16, height: 16)
            return
        }
        icon.frame = NSRect(x: 4, y: (h - 16) / 2, width: 16, height: 16)
        let x: CGFloat = 28
        if subtitle.isHidden {
            title.frame = NSRect(x: x, y: (h - 17) / 2, width: bounds.width - x - 10, height: 17)
        } else {
            title.frame = NSRect(x: x, y: h / 2 - 1, width: bounds.width - x - 10, height: 17)
            subtitle.frame = NSRect(x: x, y: h / 2 - 15, width: bounds.width - x - 10, height: 14)
        }
    }
}
