import AppKit

/// "Bookmark added" bubble (448 × 212, measured from Brave 1.100): favicon
/// preview on the left, Name field, Folder popup, Remove / Done. The bookmark is
/// added as soon as the bubble opens; edits are committed when it closes.
@MainActor
final class BookmarkBubble: NSObject, NSTextFieldDelegate {
    static let shared = BookmarkBubble()

    private lazy var window = BubbleWindow(radius: 12)
    private var node: BookmarkStore.Node?
    private var removed = false
    private var folders: [BookmarkStore.Node] = []

    private let width: CGFloat = 448
    private let height: CGFloat = 212
    private let root = SurfaceView(fill: nil)
    private let preview = SurfaceView(fill: nil, radius: 4, border: PanelColors.controlBorder)
    private let previewIcon = PassiveImageView()
    private let title = makeLabel("Bookmark added", size: 17, weight: .medium)
    private let close = IconButton(icon: .close, size: 24, iconSize: 18, label: "Close")
    private let nameLabel = makeLabel("Name", size: 14)
    private let folderLabel = makeLabel("Folder", size: 14)
    private let nameBox = SurfaceView(fill: nil, radius: 8, border: PanelColors.controlBorder)
    private let nameField = NSTextField()
    private let folderBox = SurfaceView(fill: nil, radius: 8, border: PanelColors.controlBorder)
    private let folderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let folderArrow = makeIcon(.caratDown, size: 12)
    private let remove = PillButton("Remove", style: .outlined, font: .systemFont(ofSize: 14, weight: .semibold))
    private let done = PillButton("Done", style: .filled, font: .systemFont(ofSize: 14, weight: .semibold))

    private override init() {
        super.init()
        root.frame = NSRect(x: 0, y: 0, width: width, height: height)
        preview.frame = NSRect(x: 20, y: 20, width: 108, height: 108)
        preview.addSubview(previewIcon)
        previewIcon.frame = NSRect(x: 44, y: 44, width: 20, height: 20)
        previewIcon.imageScaling = .scaleProportionallyUpOrDown
        root.addSubview(preview)
        root.place(title, x: 148, midY: 32)
        close.frame.origin = NSPoint(x: width - 40, y: 20)
        close.onClick = { [weak self] in self?.window.dismiss() }
        root.addSubview(close)
        root.place(nameLabel, x: 148, midY: 76)
        root.place(folderLabel, x: 148, midY: 120)

        nameBox.frame = NSRect(x: 200, y: 60, width: 228, height: 32)
        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.font = .systemFont(ofSize: 14)
        nameField.textColor = BraveTheme.textPrimary
        nameField.delegate = self
        nameField.cell?.isScrollable = true
        nameField.cell?.wraps = false
        nameField.frame = NSRect(x: 10, y: 7, width: 208, height: 18)
        nameBox.addSubview(nameField)
        root.addSubview(nameBox)

        folderBox.frame = NSRect(x: 200, y: 104, width: 228, height: 32)
        folderPopup.isBordered = false
        folderPopup.font = .systemFont(ofSize: 14)
        folderPopup.frame = NSRect(x: 4, y: 4, width: 200, height: 24)
        (folderPopup.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        folderBox.addSubview(folderPopup)
        folderBox.place(folderArrow, x: 228 - 26, midY: 16, size: NSSize(width: 12, height: 12))
        root.addSubview(folderBox)

        remove.frame = NSRect(x: 256, y: 160, width: 82, height: 32)
        remove.onClick = { [weak self] in self?.removeBookmark() }
        root.addSubview(remove)
        done.frame = NSRect(x: 346, y: 160, width: 82, height: 32)
        done.onClick = { [weak self] in self?.window.dismiss() }
        root.addSubview(done)
    }

    func show(for tab: Tab, controller: BrowserWindowController, anchor: NSView?) {
        // Never a sign-in (user:password@) in a bookmark, as ⌘D and the bookmarks bar drop.
        guard let url = (tab.url ?? tab.webView?.url)?.withoutSignIn else { return }
        if window.isShown { window.dismiss(); return }
        let store = BookmarkStore.shared
        let existed = store.isBookmarked(url)
        if !existed { store.add(url: url, title: tab.displayTitle, to: store.bar) }
        node = store.node(for: url)
        guard let node else { return }
        removed = false
        title.stringValue = existed ? "Edit bookmark" : "Bookmark added"
        title.frame.size = title.fittingSize
        nameField.stringValue = node.title
        previewIcon.image = Icons.favicon(for: tab) ?? BraveIcons.image(.globe, size: 18)
        previewIcon.contentTintColor = BraveTheme.iconSecondary
        preview.fill = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .black : .white
        }
        fillFolders(selecting: parent(of: node))

        window.onClose = { [weak self] in self?.commit() }
        let appearance = controller.model.isPrivate ? NSAppearance(named: .darkAqua) : nil
        if let anchor {
            window.show(root, below: anchor, alignment: .leading, appearance: appearance)
        } else if let parent = controller.window {
            // Opened from a menu: under the toolbar, at the left of the page.
            let container = controller.webContainer
            let rect = parent.convertToScreen(container.convert(container.bounds, to: nil))
            let top = NSRect(x: rect.minX + 200, y: rect.maxY, width: 28, height: 0)
            window.show(root, at: top, in: parent, alignment: .leading, appearance: appearance)
        }
        window.makeFirstResponder(nameField)
        nameField.selectText(nil)
        setFocused(true)
    }

    private func setFocused(_ focused: Bool) {
        nameBox.border = focused ? BraveTheme.focusRing : PanelColors.controlBorder
        nameBox.borderWidth = focused ? 2 : 1
    }

    func controlTextDidBeginEditing(_ obj: Notification) { setFocused(true) }
    func controlTextDidEndEditing(_ obj: Notification) { setFocused(false) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { window.dismiss(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { window.dismiss(); return true }
        return false
    }

    // MARK: Folders

    private func fillFolders(selecting selected: BookmarkStore.Node?) {
        let store = BookmarkStore.shared
        folders = []
        folderPopup.removeAllItems()
        func add(_ folder: BookmarkStore.Node, depth: Int) {
            folders.append(folder)
            // Not addItem(withTitle:): it drops an earlier item with the same title, and the
            // popup's indexes would no longer be `folders`' (two folders may share a name).
            let item = NSMenuItem(title: folder.title, action: nil, keyEquivalent: "")
            item.indentationLevel = depth
            folderPopup.menu?.addItem(item)
            for child in folder.children ?? [] where child.isFolder { add(child, depth: depth + 1) }
        }
        add(store.bar, depth: 0)
        add(store.other, depth: 0)
        if let selected, let index = folders.firstIndex(where: { $0 === selected }) {
            folderPopup.selectItem(at: index)
        }
    }

    private func parent(of node: BookmarkStore.Node) -> BookmarkStore.Node? {
        func search(_ folder: BookmarkStore.Node) -> BookmarkStore.Node? {
            for child in folder.children ?? [] {
                if child === node { return folder }
                if child.isFolder, let found = search(child) { return found }
            }
            return nil
        }
        return search(BookmarkStore.shared.bar) ?? search(BookmarkStore.shared.other)
    }

    // MARK: Actions

    private func removeBookmark() {
        if let node { BookmarkStore.shared.remove(node) }
        removed = true
        node = nil
        window.dismiss()
    }

    private func commit() {
        guard !removed, let node else { return }
        let store = BookmarkStore.shared
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty && name != node.title { store.rename(node, title: name, url: node.url) }
        let index = folderPopup.indexOfSelectedItem
        if folders.indices.contains(index) {
            let target = folders[index]
            if parent(of: node) !== target { store.move(node, to: target, index: target.children?.count ?? 0) }
        }
        self.node = nil
    }

    #if DEBUG
    /// Self-tests: the folder menu's items and the folders they stand for.
    var testFolderCounts: (items: Int, folders: Int) { (folderPopup.numberOfItems, folders.count) }
    func testClose() { window.dismiss() }
    #endif
}
