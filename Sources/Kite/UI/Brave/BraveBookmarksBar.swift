import AppKit

/// Bookmarks bar (spec §6.1): 34 pt + 1 pt separator under the toolbar. Shown
/// on the New Tab Page when there are bookmarks to show, always when "Always
/// Show Bookmarks Bar" is on. No empty-state nag and no Apps shortcut: an empty
/// bar is just empty. Folders open menus; items that don't fit go into the »
/// overflow menu. Links dropped on it become bookmarks.
@MainActor
final class BraveBookmarksBar: NSView {
    unowned let chrome: BraveChrome
    private var controller: BrowserWindowController { chrome.controller }
    var palette: BravePalette {
        didSet {
            overflow.palette = palette
            for item in items { item.palette = palette }
            needsDisplay = true
        }
    }
    static let height: CGFloat = 35

    private let overflow: BraveButton
    private var items: [BookmarkItemView] = []
    private let separator = CALayer()

    init(chrome: BraveChrome) {
        self.chrome = chrome
        palette = chrome.palette
        overflow = BraveButton(icon: .caratRight, iconSize: 16, palette: chrome.palette, label: "More bookmarks")
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(separator)
        overflow.onClick = { [weak self] _ in self?.showOverflow() }
        addSubview(overflow)
        registerForDraggedTypes([.URL])
        BookmarkStore.shared.observe(self) { [weak self] in self?.rebuild() }
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateLayer() {
        layer?.backgroundColor = palette.toolbar.cgColor
        withoutAnimation { separator.backgroundColor = palette.toolbarSeparator.cgColor }
    }

    func rebuild() {
        for item in items { item.removeFromSuperview() }
        items = (BookmarkStore.shared.bar.children ?? []).map { node in
            let view = BookmarkItemView(node: node, palette: palette)
            view.onClick = { [weak self, weak view] event in
                guard let self, let view else { return }
                self.activate(view.node, from: view, event: event)
            }
            view.onMenu = { [weak self] node in self?.contextMenu(for: node) ?? NSMenu() }
            addSubview(view)
            return view
        }
        needsLayout = true
    }

    /// Whether the bar has anything to show.
    var isEmpty: Bool { items.isEmpty }

    override func layout() {
        super.layout()
        var x: CGFloat = 6
        let limit = bounds.width - 6 - 28 - 4
        var hidden = false
        for item in items {
            if hidden {
                item.isHidden = true
                continue
            }
            let width = item.preferredWidth
            if x + width > limit {
                item.isHidden = true
                hidden = true
            } else {
                item.isHidden = false
                item.frame = NSRect(x: x, y: 3, width: width, height: 28)
                x += width + 2
            }
        }
        overflow.isHidden = !hidden
        overflow.frame = NSRect(x: bounds.width - 6 - 28, y: 3, width: 28, height: 28)
        withoutAnimation { separator.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1) }
    }

    // MARK: Actions

    private func activate(_ node: BookmarkStore.Node, from view: NSView, event: NSEvent) {
        if node.isFolder {
            let menu = folderMenu(node)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
        } else if let url = node.url {
            let newTab = event.modifierFlags.contains(.command) || event.buttonNumber == 2
            controller.openBookmark(url, newTab: newTab)
        }
    }

    private func folderMenu(_ folder: BookmarkStore.Node) -> NSMenu {
        let menu = NSMenu()
        for child in folder.children ?? [] { menu.addItem(menuItem(for: child)) }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: "(empty)", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else if (folder.children ?? []).contains(where: { !$0.isFolder }) {
            menu.addItem(.separator())
            let all = NSMenuItem(title: "Open All", action: #selector(openAll(_:)), keyEquivalent: "")
            all.target = self
            all.representedObject = folder
            menu.addItem(all)
        }
        return menu
    }

    private func menuItem(for node: BookmarkStore.Node) -> NSMenuItem {
        let item = NSMenuItem(title: node.title.isEmpty ? (node.url.map(SuggestionEngine.display) ?? "") : node.title,
                              action: node.isFolder ? nil : #selector(openBookmark(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = node
        if node.isFolder {
            item.image = BraveIcons.image(.folder, size: 16)
            // Subfolders fill when they open, not when the parent menu is built.
            item.submenu = LazyMenu(title: node.title) { [weak self] menu in
                guard let self else { return }
                let built = self.folderMenu(node)
                let items = built.items
                built.removeAllItems()
                items.forEach(menu.addItem)
            }
        } else {
            item.image = AppMenu.menuFavicon(node.url)
        }
        return item
    }

    private func showOverflow() {
        let menu = NSMenu()
        for item in items where item.isHidden { menu.addItem(menuItem(for: item.node)) }
        overflow.popUp(menu)
    }

    @objc private func openBookmark(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? BookmarkStore.Node, let url = node.url else { return }
        controller.openBookmark(url, newTab: NSApp.currentEvent?.modifierFlags.contains(.command) ?? false)
    }

    @objc private func openAll(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? BookmarkStore.Node else { return }
        for url in (folder.children ?? []).compactMap(\.url) { controller.model.newTab(url: url, select: false) }
    }

    private func contextMenu(for node: BookmarkStore.Node) -> NSMenu {
        let menu = NSMenu()
        if let url = node.url {
            let open = NSMenuItem(title: "Open in New Tab", action: #selector(openInNewTab(_:)), keyEquivalent: "")
            open.representedObject = url
            open.target = self
            menu.addItem(open)
            menu.addItem(.separator())
        }
        let remove = NSMenuItem(title: "Delete", action: #selector(removeNode(_:)), keyEquivalent: "")
        remove.representedObject = node
        remove.target = self
        menu.addItem(remove)
        menu.addItem(.separator())
        let manager = NSMenuItem(title: "Bookmark Manager", action: #selector(openManager), keyEquivalent: "")
        manager.target = self
        menu.addItem(manager)
        let always = NSMenuItem(title: "Always Show Bookmarks Bar", action: #selector(toggleAlways), keyEquivalent: "")
        always.target = self
        always.state = Preferences.shared.showBookmarksBar ? .on : .off
        menu.addItem(always)
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let manager = NSMenuItem(title: "Bookmark Manager", action: #selector(openManager), keyEquivalent: "")
        manager.target = self
        menu.addItem(manager)
        let always = NSMenuItem(title: "Always Show Bookmarks Bar", action: #selector(toggleAlways), keyEquivalent: "")
        always.target = self
        always.state = Preferences.shared.showBookmarksBar ? .on : .off
        menu.addItem(always)
        return menu
    }

    @objc private func openInNewTab(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { controller.openBookmark(url, newTab: true) }
    }

    @objc private func removeNode(_ sender: NSMenuItem) {
        if let node = sender.representedObject as? BookmarkStore.Node { BookmarkStore.shared.remove(node) }
    }

    @objc private func openManager() {
        if let url = InternalPages.resolve("kite://bookmarks") { controller.open(url, newTab: true) }
    }

    @objc private func toggleAlways() { Preferences.shared.showBookmarksBar.toggle() }

    // MARK: Drop a link to bookmark it

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        guard let url = URLDrop.url(from: sender)?.withoutSignIn else { return false }   // web pages only from a page's drag
        let title = pasteboard.string(forType: NSPasteboard.PasteboardType("public.url-name"))
            ?? controller.model.allTabs.first { $0.url?.withoutSignIn == url }?.title
            ?? url.host ?? url.absoluteString
        // Insert at the drop position.
        let x = convert(sender.draggingLocation, from: nil).x
        let index = items.firstIndex { !$0.isHidden && $0.frame.midX > x } ?? items.count
        BookmarkStore.shared.add(url: url, title: title)
        if let node = BookmarkStore.shared.bar.children?.last, node.url == url {
            BookmarkStore.shared.move(node, to: BookmarkStore.shared.bar, index: index)
        }
        return true
    }
}

/// One bookmark or folder button on the bar: favicon/folder icon + 12 pt title.
@MainActor
private final class BookmarkItemView: NSView {
    /// Click-through: the click that brings the window forward also acts (Chromium).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let node: BookmarkStore.Node
    var palette: BravePalette { didSet { needsDisplay = true } }
    var onClick: ((NSEvent) -> Void)?
    var onMenu: ((BookmarkStore.Node) -> NSMenu)?
    private let icon = IconLayer()
    private let image = CALayer()
    private let label = NSTextField(labelWithString: "")
    private var hovered = false
    private var pressed = false
    private static let maxTitleWidth: CGFloat = 150

    init(node: BookmarkStore.Node, palette: BravePalette) {
        self.node = node
        self.palette = palette
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = 8
        image.contentsGravity = .resizeAspect
        layer?.addSublayer(icon)
        layer?.addSublayer(image)
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = node.title.isEmpty ? (node.url.map(SuggestionEngine.display) ?? "") : node.title
        addSubview(label)
        if node.isFolder {
            icon.set(.folder, size: 16)
        } else if let favicon = FaviconStore.shared.cachedIcon(for: node.url) {
            image.contents = favicon.cgImage(forProposedRect: nil, context: nil, hints: nil)
            icon.isHidden = true
        } else {
            icon.set(.globe, size: 16)
        }
        toolTip = node.url.map { "\(label.stringValue)\n\($0.absoluteString)" } ?? label.stringValue
        setAccessibilityElement(true)
        setAccessibilityRole(node.isFolder ? .menuButton : .button)
        setAccessibilityLabel(label.stringValue)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick(NSEvent.plainClick(in: window))   // no modifiers: opens here, like a plain click
        return true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var preferredWidth: CGFloat {
        let text = label.stringValue.isEmpty ? 0 : min(ceil(label.intrinsicContentSize.width), Self.maxTitleWidth) + 6
        return 6 + 16 + text + 6
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            icon.frame = CGRect(x: 6, y: 6, width: 16, height: 16)
            image.frame = icon.frame
        }
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 28, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - 28 - 6), height: height)
    }

    override func updateLayer() {
        layer?.backgroundColor = pressed ? palette.buttonPressed.cgColor : hovered ? palette.buttonHover.cgColor : nil
        label.textColor = palette.textPrimary
        withoutAnimation { icon.fillColor = palette.toolbarIcon.cgColor }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
        if node.isFolder { pressed = false; onClick?(event); needsDisplay = true }
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?(event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, !node.isFolder { onClick?(event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { onMenu?(node) }
}
