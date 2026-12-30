import AppKit

/// A top-level entry of a space's Pinned section.
enum ArcPinnedItem {
    case tab(Tab)
    case folder(PinnedFolder)

    var tab: Tab? { if case .tab(let tab) = self { return tab }; return nil }
    var folder: PinnedFolder? { if case .folder(let folder) = self { return folder }; return nil }
}

// MARK: - Pinned layout (folders)

/// The Pinned section as Arc shows it: top-level tabs and folders interleaved.
/// Storage stays flat (`Space.pinned`, `Tab.folderID`, `PinnedFolder.position`);
/// these helpers read and rewrite it.
extension Space {
    func folder(id: UUID?) -> PinnedFolder? {
        guard let id else { return nil }
        return folders.first { $0.id == id }
    }

    func isTopLevel(_ tab: Tab) -> Bool { folder(id: tab.folderID) == nil }

    /// Top-level items in display order, without `excluding` (a dragged tab).
    func pinnedItems(excluding: Tab? = nil) -> [ArcPinnedItem] {
        pinnedItems(excluding: excluding.map { [$0] } ?? [])
    }

    /// Top-level items in display order, without the tabs in `excluding` (a dragged split's panes).
    func pinnedItems(excluding: [Tab]) -> [ArcPinnedItem] {
        // Positions count top-level tabs *including* the excluded one.
        let tops = pinned.filter { isTopLevel($0) }
        let ordered = folders.enumerated().sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }
            .map(\.element)
        var items: [ArcPinnedItem] = []
        var next = 0
        for (k, tab) in tops.enumerated() {
            while next < ordered.count, ordered[next].position <= k { items.append(.folder(ordered[next])); next += 1 }
            if !excluding.contains(where: { $0 === tab }) { items.append(.tab(tab)) }
        }
        while next < ordered.count { items.append(.folder(ordered[next])); next += 1 }
        return items
    }

    func children(of folder: PinnedFolder, excluding: Tab? = nil) -> [Tab] {
        pinned.filter { $0.folderID == folder.id && $0 !== excluding }
    }

    func children(of folder: PinnedFolder, excluding: [Tab]) -> [Tab] {
        pinned.filter { tab in tab.folderID == folder.id && !excluding.contains { $0 === tab } }
    }

    /// Every folder's `children(of:excluding:)` in one pass, by folder id (folders without tabs: no entry).
    func childrenByFolder(excluding: Tab? = nil) -> [UUID: [Tab]] {
        childrenByFolder(excluding: excluding.map { [$0] } ?? [])
    }

    func childrenByFolder(excluding: [Tab]) -> [UUID: [Tab]] {
        var map: [UUID: [Tab]] = [:]
        guard !folders.isEmpty else { return map }
        for tab in pinned where !excluding.contains(where: { $0 === tab }) {
            if let id = tab.folderID { map[id, default: []].append(tab) }
        }
        return map
    }

    /// Rewrites `pinned` order, folder membership and positions from a layout.
    func applyPinnedLayout(_ items: [ArcPinnedItem], children: [UUID: [Tab]]) {
        var flat: [Tab] = []
        var ordered: [PinnedFolder] = []
        var tops = 0
        for item in items {
            switch item {
            case .tab(let tab):
                tab.folderID = nil
                flat.append(tab)
                tops += 1
            case .folder(let folder):
                folder.position = tops
                ordered.append(folder)
                for child in children[folder.id] ?? [] {
                    child.folderID = folder.id
                    flat.append(child)
                }
            }
        }
        // Anything not covered (should not happen) keeps its place at the end.
        for tab in pinned where !flat.contains(tab) { tab.folderID = nil; flat.append(tab) }
        pinned = flat
        folders = ordered
    }
}

extension BrowserModel {
    /// Makes `tab` a top-level pinned tab of the current space at `index`
    /// (an index into `pinnedItems(excluding: tab)`).
    func arcMoveToPinned(_ tab: Tab, index: Int) {
        undoNote(tab.kind == .pinned ? "Move Tab" : "Pin Tab")
        let space = currentSpace
        if tab.kind != .pinned || !space.pinned.contains(tab) { move(tab, to: .pinned, index: .max) }
        var items = space.pinnedItems(excluding: tab)
        items.insert(.tab(tab), at: max(0, min(index, items.count)))
        space.applyPinnedLayout(items, children: childMap(space, excluding: tab))
        structureDidChange()
    }

    /// Files `tab` into `folder` (current space) at `index` among its children.
    func arcMove(_ tab: Tab, toFolder folder: PinnedFolder, index: Int) {
        let space = currentSpace
        guard space.folders.contains(where: { $0 === folder }) else { return }
        undoNote("Move Tab to Folder")
        if tab.kind != .pinned || !space.pinned.contains(tab) { move(tab, to: .pinned, index: .max) }
        var map = childMap(space, excluding: tab)
        var kids = map[folder.id] ?? []
        kids.insert(tab, at: max(0, min(index, kids.count)))
        map[folder.id] = kids
        space.applyPinnedLayout(space.pinnedItems(excluding: tab), children: map)
        structureDidChange()
    }

    private func childMap(_ space: Space, excluding: Tab?) -> [UUID: [Tab]] {
        var map: [UUID: [Tab]] = [:]
        for folder in space.folders { map[folder.id] = space.children(of: folder, excluding: excluding) }
        return map
    }

    /// New folder at the end of the current space's Pinned section (with `tab` in it).
    @discardableResult
    func arcNewFolder(named name: String = "New Folder", with tabs: [Tab] = []) -> PinnedFolder {
        undoNote("New Folder")
        let space = currentSpace
        let folder = PinnedFolder(name: name, position: space.pinned.filter { space.isTopLevel($0) }.count)
        space.folders.append(folder)
        if tabs.isEmpty {
            structureDidChange()
        } else {
            for (index, tab) in tabs.enumerated() { arcMove(tab, toFolder: folder, index: index) }
        }
        return folder
    }

    func arcRename(_ folder: PinnedFolder, to name: String) {
        if name != folder.name { undoNote("Rename Folder") }
        folder.name = name
        structureDidChange()
    }

    func arcSetCollapsed(_ folder: PinnedFolder, _ collapsed: Bool) {
        guard folder.isCollapsed != collapsed else { return }
        folder.isCollapsed = collapsed
        structureDidChange()
    }

    /// Removes a folder; its tabs stay pinned where the folder was.
    func arcUngroup(_ folder: PinnedFolder) {
        guard let space = spaces.first(where: { $0.folders.contains { $0 === folder } }) else { return }
        undoNote("Remove Folder")
        var items: [ArcPinnedItem] = []
        for item in space.pinnedItems() {
            if let f = item.folder, f === folder {
                items += space.children(of: folder).map { .tab($0) }
            } else {
                items.append(item)
            }
        }
        var map: [UUID: [Tab]] = [:]
        for f in space.folders where f !== folder { map[f.id] = space.children(of: f) }
        space.applyPinnedLayout(items, children: map)
        structureDidChange()
    }

    /// Removes a folder and closes its tabs (⌘⇧T brings them back as Today tabs).
    func arcDeleteFolder(_ folder: PinnedFolder) {
        guard let space = spaces.first(where: { $0.folders.contains { $0 === folder } }) else { return }
        undoNote("Delete Folder")
        let kids = space.children(of: folder)
        arcUngroup(folder)
        for tab in kids {
            move(tab, to: .tabs, index: 0)
            close(tab)
        }
    }
}

// MARK: - Folder row

/// A folder in the Pinned section: folder glyph, semibold name, a disclosure
/// chevron. Click toggles it, double-click renames, right-click for the menu.
final class ArcFolderRowView: ArcHoverView, NSTextFieldDelegate {
    let folder: PinnedFolder
    unowned let chrome: ArcChrome
    /// Arc's folder glyph: a light folder with a muted outline.
    private let iconFill = ArcIconLayer()
    private let icon = ArcIconLayer()
    private let chevron = ArcIconLayer()
    private let name = ArcTitleLabel()
    var titleInk: NSColor? { didSet { needsDisplay = true } }
    private var editor: NSTextField?
    /// A dragged tab would land in this (collapsed) folder.
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true } } }

    init(folder: PinnedFolder, chrome: ArcChrome) {
        self.folder = folder
        self.chrome = chrome
        super.init(frame: .zero)
        layer?.addSublayer(iconFill)
        layer?.addSublayer(icon)
        layer?.addSublayer(chevron)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        addSubview(name)
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// What the row shows, as of the last `update()`.
    private struct Shown: Equatable {
        var name: String
        var isCollapsed: Bool
        var scale: CGFloat
    }
    private var shown: Shown?
    private var current: Shown {
        Shown(name: folder.name, isCollapsed: folder.isCollapsed, scale: window?.backingScaleFactor ?? 2)
    }

    /// `update()` when something it shows changed (every tab opened, closed or moved asks).
    func updateIfNeeded() {
        if current != shown { update() }
    }

    /// Leaving the window resets the hover without a redraw: the next reload redraws.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shown = nil
    }

    func update() {
        shown = current
        let scale = window?.backingScaleFactor ?? 2
        name.stringValue = folder.name
        iconFill.setSymbol("folder.fill", size: 15, weight: .medium, scale: scale)
        icon.setSymbol("folder", size: 15, weight: .medium, scale: scale)
        chevron.setSymbol(folder.isCollapsed ? "chevron.right" : "chevron.down", size: 9, weight: .bold, scale: scale)
        toolTip = folder.name
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        update()
    }

    override func hoverChanged() { needsLayout = true }

    override func layout() {
        super.layout()
        let h = bounds.height
        CATransaction.arcWithoutAnimation {
            icon.frame = CGRect(x: 8, y: (h - 20) / 2, width: 20, height: 20)
            iconFill.frame = icon.frame
            chevron.frame = CGRect(x: bounds.width - 24, y: (h - 14) / 2, width: 14, height: 14)
            chevron.opacity = isHovered || folder.isCollapsed ? 1 : 0
        }
        let x: CGFloat = 36
        name.frame = NSRect(x: x, y: 0, width: max(0, bounds.width - x - 30), height: h)
        editor?.frame = NSRect(x: x - 3, y: (h - 22) / 2, width: max(0, bounds.width - x - 26), height: 22)
    }

    override func updateLayer() {
        layer?.cornerRadius = ArcMetrics.itemRadius
        layer?.cornerCurve = .continuous
        let fill: NSColor? = isDropTarget ? ArcColor.dragHint : isPressed ? ArcColor.itemPressed
            : isHovered ? ArcColor.itemHovered : nil
        layer?.backgroundColor = fill?.cgColor
        icon.tint = ArcColor.muted.cgColor
        iconFill.tint = ArcColor.folderFill.cgColor
        chevron.tint = ArcColor.sidebarForegroundDarker.cgColor
        name.textColor = titleInk ?? ArcColor.titleSelected
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        setPressed(true)
    }

    override func mouseUp(with event: NSEvent) {
        setPressed(false)
        guard editor == nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount == 2 {
            // The first click of the double-click toggled it: undo, then rename.
            chrome.model.arcSetCollapsed(folder, !folder.isCollapsed)
            beginRename()
        } else {
            chrome.model.arcSetCollapsed(folder, !folder.isCollapsed)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { chrome.folderMenu(for: folder) }

    // MARK: Rename in place

    func beginRename() {
        guard editor == nil else { return }
        let field = NSTextField(string: folder.name)
        field.font = .systemFont(ofSize: 14, weight: .semibold)
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = ArcColor.tabCurrent
        field.textColor = ArcColor.titleSelected
        field.delegate = self
        field.cell?.isScrollable = true
        field.wantsLayer = true
        field.layer?.cornerRadius = 5
        editor = field
        name.isHidden = true
        addSubview(field)
        layout()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) { endRename(commit: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { endRename(commit: false); return true }
        return false
    }

    private func endRename(commit: Bool) {
        guard let field = editor else { return }
        editor = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.delegate = nil
        field.removeFromSuperview()
        name.isHidden = false
        if commit, !text.isEmpty, text != folder.name { chrome.model.arcRename(folder, to: text) }
        update()
        chrome.restoreWebFocus()
    }
}
