import AppKit

/// Chrome/Brave tab search (320 wide): search field, "Open Tabs" (most recent
/// first, the current tab last, like Chrome) and "Recently Closed". ↑/↓ move
/// the selection, Return switches, Escape closes. The AI "Organize" tab is
/// left out.
@MainActor
final class TabSearchPanel: NSObject, NSTextFieldDelegate {
    static let shared = TabSearchPanel()

    private enum Entry {
        case open(Tab)
        case closed(index: Int, record: TabRecord)
    }

    private lazy var window = BubbleWindow(radius: 12)
    private weak var controller: BrowserWindowController?
    private let width: CGFloat = 320
    private let root = SurfaceView(fill: nil)
    private let field = NSTextField()
    private let scroll = NSScrollView()
    private let list = SurfaceView(fill: nil)
    private var entries: [Entry] = []
    private var rows: [HoverRow] = []
    private var selection = 0
    private var search: Task<Void, Never>?
    private var hoverRelease: DispatchWorkItem?
    private weak var woken: Tab?
    private weak var activatingTab: Tab?
    private var preloadedClosedURL: URL?
    private var activatingClosedURL: URL?
    private var hoveredIndex: Int?
    private var pendingReturn = false
    private var observation: ModelObservation?

    private override init() {
        super.init()
        root.place(makeIcon(.search, size: 16), x: 20, midY: 30.5, size: NSSize(width: 20, height: 20))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = BraveTheme.textPrimary
        field.placeholderAttributedString = NSAttributedString(string: "Search Tabs", attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: BraveTheme.textSecondary])
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        root.place(field, x: 53, midY: 31.5, size: NSSize(width: width - 53 - 70, height: 18))
        let shortcut = makeLabel(Shortcuts.display("searchTabs"), size: 13, color: BraveTheme.textSecondary)
        root.place(shortcut, x: width - 20 - shortcut.fittingSize.width, midY: 30.5)
        let divider = SurfaceView(fill: PanelColors.divider)
        divider.frame = NSRect(x: 0, y: 61, width: width, height: 1)
        root.addSubview(divider)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        root.addSubview(scroll)
    }

    var isShown: Bool { window.isShown }

    func show(controller: BrowserWindowController, anchor: NSView?) {
        if window.isShown { window.dismiss(); return }
        self.controller = controller
        field.stringValue = ""
        selection = 0
        TabSearch.prepare(tabs: controller.model.allTabs)
        // Always removed from the model it was added to (the panel moves between windows).
        observation?.cancel()
        observation = ModelObservation(controller.model) { [weak self] event in
            guard let self, self.window.isShown else { return }
            if case .structure = event { self.reload() }
        }
        reload()
        window.onClose = { [weak self] in
            guard let self else { return }
            self.cancelSearch()
            self.stopWarming(preserving: self.activatingTab, closedURL: self.activatingClosedURL)
            self.observation?.cancel()
            self.observation = nil
            self.rows.forEach { $0.removeFromSuperview() }
            self.rows = []
            self.entries = []
        }
        let appearance = controller.model.isPrivate ? NSAppearance(named: .darkAqua) : nil
        if let anchor {
            window.show(root, below: anchor, alignment: .leading, appearance: appearance)
        } else if let parent = controller.window, let content = parent.contentView {
            // Keyboard fallback when the sidebar is hidden.
            let frame = parent.convertToScreen(content.convert(content.bounds, to: nil))
            let rect = NSRect(x: frame.maxX - 38, y: frame.maxY - 34, width: 28, height: 0)
            window.show(root, at: rect, in: parent, alignment: .trailing, appearance: appearance)
        }
        window.makeFirstResponder(field)
    }

    // MARK: Data

    private func reload() {
        guard let model = controller?.model else { return }
        let query = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        func matches(_ title: String, _ url: URL?) -> Bool {
            query.isEmpty || title.lowercased().contains(query) || (url?.absoluteString.lowercased().contains(query) ?? false)
        }
        cancelSearch()
        let current = model.selectedTab
        var tabs = (query.isEmpty ? model.stripTabs : model.allTabs).filter { $0 !== current }
            .sorted { $0.lastActive > $1.lastActive }
        if let current { tabs.append(current) }
        let closed = model.recentlyClosed.enumerated()
            .filter { matches($0.element.title, $0.element.url) }
            .prefix(10)
            .map { Entry.closed(index: $0.offset, record: $0.element) }
        guard !query.isEmpty else {
            stopWarming()
            display(tabs, closed: closed)
            warmConnections(for: tabs)
            return
        }
        let quick = TabSearch.quickRank(query, tabs: tabs)
        if query.count == 1 {
            let open = quick.map(\.tab)
            display(open, closed: closed)
            if open.count == 1 {
                warmOpen(primary: open[0], neighbors: [], wake: true, probability: 0.90)
            } else {
                stopWarming()
                warmConnections(for: open)
            }
            return
        }
        if !quick.isEmpty {
            let open = quick.map(\.tab)
            display(open, closed: closed)
            warmOpen(primary: open[0], neighbors: Array(open.dropFirst().prefix(2)), wake: true, probability: 0.90)
        } else if !closed.isEmpty {
            display([], closed: closed)
            warmEntry(at: 0, wake: true, probability: 0.85)
        }
        search = Task { [weak self] in
            let results = await TabSearch.rank(query, tabs: tabs)
            guard !Task.isCancelled, let self else { return }
            self.search = nil
            self.display(results.map { $0.tab }, closed: closed)
            if self.pendingReturn {
                self.pendingReturn = false
                self.activate(self.selection)
            } else if let hovered = self.hoveredIndex, self.entries.indices.contains(hovered) {
                self.warmEntry(at: hovered, wake: true, probability: 0.95)
            } else if let first = results.first, self.selection == 0 {
                let shouldWake = first.direct || results.count == 1 || (query.count >= 3 && first.score >= 0.58)
                let neighbors = Array(results.dropFirst().prefix(2).map(\.tab))
                self.warmOpen(primary: first.tab, neighbors: neighbors, wake: shouldWake,
                              probability: first.direct ? 0.95 : 0.85)
            } else if self.entries.indices.contains(self.selection) {
                self.warmEntry(at: self.selection, wake: true, probability: 0.95)
            } else {
                self.stopWarming()
            }
        }
    }

    private func cancelSearch() {
        search?.cancel()
        search = nil
        pendingReturn = false
    }

    private func stopOpenWake(preserving keep: Tab? = nil) {
        if let woken, woken !== keep { Preloader.shared.endTabSearch(woken) }
        woken = nil
    }

    private func stopClosedPreload(preserving keepURL: URL? = nil) {
        guard let url = preloadedClosedURL else { return }
        preloadedClosedURL = nil
        if let keepURL, Preloader.sameTarget(url, keepURL) { return }
        if let model = controller?.model { Preloader.shared.dropTabSearchClosed(url, in: model) }
    }

    private func stopWarming(preserving keepTab: Tab? = nil, closedURL keepURL: URL? = nil) {
        hoverRelease?.cancel()
        hoverRelease = nil
        hoveredIndex = nil
        stopOpenWake(preserving: keepTab)
        stopClosedPreload(preserving: keepURL)
    }

    private func rowHoverChanged(index: Int, hovering: Bool) {
        if hovering {
            hoverRelease?.cancel()
            hoverRelease = nil
            hoveredIndex = index
            warmEntry(at: index, wake: true, probability: 0.95)
        } else if hoveredIndex == index {
            hoveredIndex = nil
            hoverRelease?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.window.isShown, self.hoveredIndex == nil else { return }
                    let query = self.field.stringValue.trimmingCharacters(in: .whitespaces)
                    if query.isEmpty {
                        self.stopWarming()
                    } else if self.entries.indices.contains(self.selection) {
                        self.warmEntry(at: self.selection, wake: true, probability: 0.90)
                    } else {
                        self.stopWarming()
                    }
                }
            }
            hoverRelease = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }

    private func warmConnections(for tabs: [Tab]) {
        guard let model = controller?.model, !model.isPrivate else { return }
        let candidates = Array(tabs.filter { !$0.isLive && $0 !== model.selectedTab }.prefix(3))
        guard !candidates.isEmpty else { return }
        Preloader.shared.preloadTabSearch(candidates, in: model, wakeFirst: false, probability: 0.45)
    }

    private func warmOpen(primary: Tab, neighbors: [Tab], wake: Bool, probability: Float) {
        guard let model = controller?.model, !model.isPrivate, model.contains(primary) else {
            stopWarming()
            return
        }
        let candidates = [primary] + neighbors.filter { $0 !== primary && model.contains($0) }.prefix(2)
        if wake {
            stopClosedPreload()
            if let old = woken, old !== primary {
                Preloader.shared.endTabSearch(old)
                woken = nil
            }
            Preloader.shared.preloadTabSearch(candidates, in: model, wakeFirst: true, probability: probability)
            if Preloader.isWoken(primary) { woken = primary }
        } else {
            stopWarming()
            Preloader.shared.preloadTabSearch(candidates, in: model, wakeFirst: false, probability: probability)
        }
    }

    private func warmEntry(at index: Int, wake: Bool, probability: Float = 0.95) {
        guard let model = controller?.model, !model.isPrivate, entries.indices.contains(index) else {
            stopWarming()
            return
        }
        switch entries[index] {
        case .open(let tab):
            var neighbors: [Tab] = []
            for offset in [index + 1, index + 2, index - 1] where entries.indices.contains(offset) {
                if case .open(let other) = entries[offset], other !== tab { neighbors.append(other) }
                if neighbors.count == 2 { break }
            }
            warmOpen(primary: tab, neighbors: neighbors, wake: wake, probability: probability)
        case .closed(_, let record):
            stopOpenWake()
            guard wake, let url = record.url else { stopClosedPreload(); return }
            if record.state == nil {
                Preloader.shared.preloadPages([url], in: model, load: [true], probabilities: [probability])
                preloadedClosedURL = url
            } else {
                stopClosedPreload()
                guard Predict.mode.warmsConnections else { return }   // Balanced: nothing ahead of time
                WebEngine.shared.prepareSpareWebView(for: model)
                Preconnect.hint(url, in: model)
            }
        }
    }

    private func display(_ open: [Tab], closed: [Entry]) {
        let next = open.map { Entry.open($0) } + closed
        let unchanged = rows.count == next.count && zip(entries, next).allSatisfy { a, b in
            switch (a, b) {
            case (.open(let x), .open(let y)): return x === y
            case (.closed(let i, let x), .closed(let j, let y)): return i == j && x.url == y.url && x.title == y.title
            default: return false
            }
        }
        if unchanged { return }
        entries = next
        let openCount = open.count
        selection = min(selection, max(entries.count - 1, 0))
        layoutList(openCount: openCount)
    }

    private func layoutList(openCount: Int) {
        hoverRelease?.cancel()
        hoverRelease = nil
        hoveredIndex = nil
        list.subviews.forEach { $0.removeFromSuperview() }
        rows = []
        let w = width
        var y: CGFloat = 0
        func header(_ title: String) {
            list.place(makeLabel(title, size: 12.5, weight: .medium, color: BraveTheme.textSecondary), x: 20, midY: y + 25)
            y += 50
        }
        if openCount > 0 { header("Open Tabs") }
        for (index, entry) in entries.enumerated() {
            if index == openCount { header("Recently Closed") }
            let row = makeRow(entry, index: index)
            row.frame.origin.y = y
            list.addSubview(row)
            rows.append(row)
            y += 48
        }
        if entries.isEmpty {
            list.place(makeLabel("No results found", size: 14, color: BraveTheme.textSecondary), x: 20, midY: y + 30)
            y += 60
        }
        y += 12
        list.frame = NSRect(x: 0, y: 0, width: w, height: y)
        let visible = min(y, 480)
        scroll.frame = NSRect(x: 0, y: 62, width: w, height: visible)
        root.frame = NSRect(x: 0, y: 0, width: w, height: 62 + visible)
        highlight(selection, selected: true)
        if selection == 0 { list.scroll(.zero) }
        if window.isShown { window.setContentHeight(root.frame.height) }
    }

    private func makeRow(_ entry: Entry, index: Int) -> HoverRow {
        let w = width
        let row = HoverRow()
        row.frame = NSRect(x: 0, y: 0, width: w, height: 48)
        let title: String, url: URL?, favicon: NSImage?, time: Date
        switch entry {
        case .open(let tab):
            title = tab.displayTitle
            url = tab.url
            favicon = Icons.favicon(for: tab)
            time = tab === controller?.model.selectedTab ? Date() : tab.lastActive
        case .closed(_, let record):
            title = record.title.isEmpty ? (record.url == nil ? "New Tab" : displayHost(record.url)) : record.title
            url = record.url
            favicon = FaviconStore.shared.cachedIcon(for: record.url)
            time = Date()
        }
        let tile = SurfaceView(fill: PanelColors.faviconTile, radius: 8)
        tile.frame = NSRect(x: 20, y: 4, width: 40, height: 40)
        let icon = PassiveImageView()
        icon.image = favicon ?? BraveIcons.image(.globe, size: 15)
        icon.contentTintColor = BraveTheme.iconSecondary
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame = NSRect(x: 12, y: 12, width: 16, height: 16)
        tile.addSubview(icon)
        row.addSubview(tile)
        let textW = w - 76 - 48
        row.place(makeLabel(title, size: 13, weight: .medium), x: 76, midY: 16, size: NSSize(width: textW, height: 17))
        var subtitle = url?.host ?? url?.absoluteString ?? ""
        if case .open(let tab) = entry {
            let detail = tab === controller?.model.selectedTab ? "Current tab" : relativeTime(since: time)
            subtitle = subtitle.isEmpty ? detail : subtitle + " · " + detail
        }
        row.place(makeLabel(subtitle, size: 12, color: BraveTheme.textSecondary), x: 76, midY: 33,
                  size: NSSize(width: textW, height: 17))
        if case .open(let tab) = entry {
            let close = IconButton(icon: .close, size: 28, iconSize: 18, label: "Close tab")
            close.isHidden = true
            close.onClick = { [weak self] in
                guard let controller = self?.controller, controller.model.contains(tab) else { return }
                controller.model.close(tab)
                // Like ⌘W in Brave: the window goes with its last tab.
                if controller.model.allTabs.isEmpty { self?.window.dismiss() }
                controller.closeIfOutOfTabs()
            }
            row.place(close, x: w - 46, midY: 24, size: NSSize(width: 28, height: 28))
            row.onHover = { [weak self, weak row, weak close] hovering in
                close?.isHidden = !(hovering || row?.isSelected == true)
                self?.rowHoverChanged(index: index, hovering: hovering)
            }
        } else {
            row.onHover = { [weak self] hovering in
                self?.rowHoverChanged(index: index, hovering: hovering)
            }
        }
        row.onPress = { [weak self] in self?.warmEntry(at: index, wake: true, probability: 1.0) }
        row.action = { [weak self] in self?.activate(index, allowDuringSearch: true) }
        row.setAccessibilityRole(.button)
        row.setAccessibilityLabel(title)
        return row
    }

    private func highlight(_ index: Int, selected: Bool) {
        guard rows.indices.contains(index) else { return }
        let row = rows[index]
        row.isSelected = selected
        row.subviews.compactMap { $0 as? IconButton }.first?.isHidden = !(selected || row.isHovered)
    }

    private func moveSelection(_ step: Int) {
        guard !entries.isEmpty else { return }
        highlight(selection, selected: false)
        selection = (selection + step + entries.count) % entries.count
        highlight(selection, selected: true)
        warmEntry(at: selection, wake: true, probability: 0.95)
        list.scrollToVisible(rows[selection].frame.insetBy(dx: 0, dy: -8))
    }

    private func activate(_ index: Int, allowDuringSearch: Bool = false) {
        guard (allowDuringSearch || search == nil), entries.indices.contains(index), let model = controller?.model else { return }
        let entry = entries[index]
        switch entry {
        case .open(let tab):
            activatingTab = tab
            activatingClosedURL = nil
        case .closed(_, let record):
            activatingTab = nil
            activatingClosedURL = record.url
        }
        window.dismiss()
        activatingTab = nil
        activatingClosedURL = nil
        switch entry {
        case .open(let tab): if model.contains(tab) { model.select(tab) }
        case .closed(let position, _): model.reopenClosedTab(at: position)
        }
    }

    #if DEBUG
    func testQuery(_ query: String, submit: Bool = false) {
        field.stringValue = query
        selection = 0
        reload()
        if submit { _ = control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) }
    }

    func testHover(_ index: Int) { warmEntry(at: index, wake: true, probability: 0.95) }
    func testMoveSelection(_ step: Int) { moveSelection(step) }
    func testActivate() { activate(selection, allowDuringSearch: true) }
    func testDismiss() { window.dismiss() }
    #endif

    // MARK: Field

    func controlTextDidChange(_ obj: Notification) { selection = 0; reload() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(-1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if search != nil { pendingReturn = true } else { activate(selection) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window.dismiss()
            return true
        default:
            return false
        }
    }
}
