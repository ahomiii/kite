import AppKit

// The arrangement of a split view's panes (Zen's split tree): leaves are tabs, inner nodes lay
// their children out in a row (left to right) or a column (top to bottom), each child taking a
// share of its parent's extent. Up to `SplitManager.maxPanes` tabs.

/// The side of a pane a tab is put on (a drop, Option-click, a pane dragged by its handle).
enum SplitEdge: String, CaseIterable, Sendable {
    case left, right, top, bottom

    var axis: SplitNode.Axis { self == .left || self == .right ? .row : .column }
    /// Before the pane it goes beside (left of it, above it).
    var isLeading: Bool { self == .left || self == .top }

    /// The part of `rect` a tab put on this side takes (drop previews), `gutter` apart from the rest.
    func half(of rect: NSRect, gutter: CGFloat) -> NSRect {
        let w = max(0, (rect.width - gutter) / 2), h = max(0, (rect.height - gutter) / 2)
        switch self {
        case .left: return NSRect(x: rect.minX, y: rect.minY, width: w, height: rect.height)
        case .right: return NSRect(x: rect.maxX - w, y: rect.minY, width: w, height: rect.height)
        case .top: return NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: h)
        case .bottom: return NSRect(x: rect.minX, y: rect.maxY - h, width: rect.width, height: h)
        }
    }

    /// The side of `rect` nearest to `point` (relative to the rect's size; flipped coordinates).
    static func nearest(to point: NSPoint, in rect: NSRect) -> SplitEdge {
        guard rect.width > 0, rect.height > 0 else { return .right }
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        let distances: [(SplitEdge, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
        return distances.min { $0.1 < $1.1 }!.0
    }
}

/// The ready-made arrangements (Zen: vertical, horizontal, grid).
enum SplitLayout: String, CaseIterable, Codable, Sendable {
    /// Side by side.
    case columns
    /// One above the other.
    case rows
    /// Two by two (three: two stacked beside one).
    case grid

    var title: String {
        switch self {
        case .columns: "Side by Side"
        case .rows: "Stacked"
        case .grid: "Grid"
        }
    }

    var symbol: String {
        switch self {
        case .columns: "rectangle.split.2x1"
        case .rows: "rectangle.split.1x2"
        case .grid: "rectangle.split.2x2"
        }
    }
}

/// A node of the split tree: a tab (leaf) or a row / column of nodes.
@MainActor
final class SplitNode {
    enum Axis: String, Codable, Sendable {
        /// Children left to right.
        case row
        /// Children top to bottom.
        case column

        var other: Axis { self == .row ? .column : .row }
    }

    fileprivate(set) var tab: Tab?
    fileprivate(set) var axis: Axis
    fileprivate(set) var children: [SplitNode] = []
    fileprivate(set) weak var parent: SplitNode?
    /// Share of the parent's extent along the parent's axis; siblings add up to 1.
    var size: CGFloat

    init(tab: Tab, size: CGFloat = 1) {
        self.tab = tab
        axis = .row
        self.size = size
    }

    init(axis: Axis, children: [SplitNode], size: CGFloat = 1) {
        self.axis = axis
        self.size = size
        setChildren(children)
    }

    var isLeaf: Bool { tab != nil }

    /// The tabs in reading order (depth first).
    var leaves: [Tab] {
        if let tab { return [tab] }
        return children.flatMap(\.leaves)
    }

    func leaf(for tab: Tab) -> SplitNode? {
        if self.tab === tab { return self }
        for child in children { if let found = child.leaf(for: tab) { return found } }
        return nil
    }

    /// Inner nodes, this one included (dividers).
    var branches: [SplitNode] { isLeaf ? [] : [self] + children.flatMap(\.branches) }

    fileprivate func setChildren(_ nodes: [SplitNode]) {
        children = nodes
        for node in nodes { node.parent = self }
        equalizeIfNeeded()
    }

    /// Shares that don't add up (a removal, a restored file) are scaled back to 1.
    fileprivate func equalizeIfNeeded() {
        guard !children.isEmpty else { return }
        for child in children where !(child.size.isFinite && child.size > 0) { child.size = 1 / CGFloat(children.count) }
        let total = children.reduce(0) { $0 + $1.size }
        guard abs(total - 1) > 0.0001 else { return }
        for child in children { child.size /= total }
    }

    /// Gives every child the same share, all the way down (double-click on a divider).
    func equalize() {
        for child in children { child.size = 1 / CGFloat(children.count) }
    }
}

/// Tabs shown together in the page area: a tree of panes and the arrangement it came from.
/// Groups live in the window (`SplitManager`) and in its session record (`SplitRecord`).
@MainActor
final class SplitGroup {
    let id: UUID
    private(set) var root: SplitNode
    /// The ready-made arrangement last applied; nil once panes were moved by hand.
    private(set) var layout: SplitLayout?

    init(tabs: [Tab], layout: SplitLayout = .columns, id: UUID = UUID()) {
        self.id = id
        self.layout = layout
        root = Self.tree(for: tabs, layout: layout)
    }

    private init(id: UUID, root: SplitNode, layout: SplitLayout?) {
        self.id = id
        self.root = root
        self.layout = layout
    }

    /// The panes' tabs in reading order (the sidebar row's order).
    var tabs: [Tab] { root.leaves }
    var count: Int { tabs.count }

    func contains(_ tab: Tab) -> Bool { root.leaf(for: tab) != nil }

    /// Another pane's tab (the first).
    func partner(of tab: Tab) -> Tab? { tabs.first { $0 !== tab } }

    /// The pane whose page lies along `edge` of the page area, where the chrome on that side
    /// meets it: on the left edge the first column's, on the right edge the last column's, and
    /// of the panes stacked along that edge the top one (the Vertical sidebar takes its colors).
    /// Which pane has the focus does not matter.
    func pane(along edge: PageEdge) -> Tab? {
        var node = root
        while !node.isLeaf {
            let next = node.axis == .row && edge == .trailing ? node.children.last : node.children.first
            guard let next else { return nil }
            node = next
        }
        return node.tab
    }

    /// The tab next to `tab` in reading order (the one before it, else the one after).
    func neighbor(of tab: Tab) -> Tab? {
        let all = tabs
        guard let index = all.firstIndex(where: { $0 === tab }) else { return all.first }
        if index > 0 { return all[index - 1] }
        return all.count > 1 ? all[1] : nil
    }

    // MARK: Arranging

    /// Zen's `calculateLayoutTree`: columns, rows, or a grid of stacked pairs.
    static func tree(for tabs: [Tab], layout: SplitLayout) -> SplitNode {
        let share = 1 / CGFloat(max(tabs.count, 1))
        switch layout {
        case .columns where tabs.count > 1, .grid where tabs.count <= 2:
            return SplitNode(axis: .row, children: tabs.map { SplitNode(tab: $0, size: share) })
        case .rows where tabs.count > 1:
            return SplitNode(axis: .column, children: tabs.map { SplitNode(tab: $0, size: share) })
        case .grid:
            var columns: [SplitNode] = []
            var index = 0
            while index + 1 < tabs.count {
                columns.append(SplitNode(axis: .column, children: [SplitNode(tab: tabs[index], size: 0.5),
                                                                   SplitNode(tab: tabs[index + 1], size: 0.5)]))
                index += 2
            }
            if index < tabs.count { columns.append(SplitNode(tab: tabs[index])) }
            let width = 1 / CGFloat(columns.count)
            for column in columns { column.size = width }
            return SplitNode(axis: .row, children: columns)
        default:
            return tabs.first.map { SplitNode(tab: $0) } ?? SplitNode(axis: .row, children: [])
        }
    }

    /// Re-arranges the panes in a ready-made layout, keeping their order.
    func arrange(_ layout: SplitLayout) {
        self.layout = layout
        root = Self.tree(for: tabs, layout: layout)
    }

    /// Puts `tab` (not in the group) on `edge` of `target`'s pane; `target`'s pane gives up half its room.
    @discardableResult
    func insert(_ tab: Tab, beside target: Tab, edge: SplitEdge) -> Bool {
        guard !contains(tab), let node = root.leaf(for: target) else { return false }
        layout = nil
        if let parent = node.parent, parent.axis == edge.axis, let index = parent.children.firstIndex(where: { $0 === node }) {
            let share = node.size / 2
            node.size = share
            let added = SplitNode(tab: tab, size: share)
            added.parent = parent
            parent.children.insert(added, at: edge.isLeading ? index : index + 1)
        } else {
            let added = SplitNode(tab: tab, size: 0.5)
            let size = node.size, parent = node.parent
            let index = parent?.children.firstIndex { $0 === node }
            node.size = 0.5
            let pair = SplitNode(axis: edge.axis, children: edge.isLeading ? [added, node] : [node, added], size: size)
            if let parent, let index {
                parent.children[index] = pair
                pair.parent = parent
            } else {
                root = pair
                pair.parent = nil
            }
        }
        // Children of the same axis as their parent fold into it (Zen keeps the tree that way).
        normalize(root)
        return true
    }

    /// Takes `tab`'s pane out; the panes around it take its room. False if it isn't in the group
    /// or is its only pane.
    @discardableResult
    func remove(_ tab: Tab) -> Bool {
        guard let node = root.leaf(for: tab), let parent = node.parent,
              let index = parent.children.firstIndex(where: { $0 === node }) else { return false }
        parent.children.remove(at: index)
        node.parent = nil
        let left = 1 - node.size
        if left > 0.0001 { for child in parent.children { child.size /= left } } else { parent.equalize() }
        if parent.children.count == 1 { replace(parent, with: parent.children[0]) }
        normalize(root)
        return true
    }

    /// Moves `tab`'s pane to `edge` of `target`'s pane.
    @discardableResult
    func move(_ tab: Tab, beside target: Tab, edge: SplitEdge) -> Bool {
        guard tab !== target, contains(tab), contains(target), count > 1 else { return false }
        if count == 2 {
            // Two panes: the pair only turns or swaps.
            let pair = SplitNode(axis: edge.axis, children: edge.isLeading ? [SplitNode(tab: tab, size: 0.5), SplitNode(tab: target, size: 0.5)]
                                                                           : [SplitNode(tab: target, size: 0.5), SplitNode(tab: tab, size: 0.5)])
            root = pair
            layout = edge.axis == .row ? .columns : .rows
            return true
        }
        guard remove(tab) else { return false }
        return insert(tab, beside: target, edge: edge)
    }

    /// The two panes trade places (their sizes stay where they are).
    func swap(_ a: Tab, _ b: Tab) {
        guard a !== b, let x = root.leaf(for: a), let y = root.leaf(for: b) else { return }
        x.tab = b
        y.tab = a
    }

    /// Puts `tab` at `index` of the reading order (a pill dragged along the sidebar's split row);
    /// the panes in between shift along. The arrangement and every place's size stay: the tabs
    /// move through the places. False when nothing changes.
    @discardableResult
    func reorder(_ tab: Tab, to index: Int) -> Bool {
        var order = tabs
        guard let from = order.firstIndex(where: { $0 === tab }) else { return false }
        let to = max(0, min(index, order.count - 1))
        guard from != to else { return false }
        order.remove(at: from)
        order.insert(tab, at: to)
        var leaves: [SplitNode] = []
        func collect(_ node: SplitNode) { if node.isLeaf { leaves.append(node) } else { node.children.forEach(collect) } }
        collect(root)
        for (leaf, tab) in zip(leaves, order) { leaf.tab = tab }
        return true
    }

    /// `new` (not in the group) takes `old`'s pane.
    func replace(_ old: Tab, with new: Tab) {
        guard !contains(new), let node = root.leaf(for: old) else { return }
        node.tab = new
    }

    /// Reverses the panes' order, the arrangement kept (Swap Tab Positions).
    func reverse() {
        func flip(_ node: SplitNode) {
            node.children.reverse()
            node.children.forEach(flip)
        }
        flip(root)
    }

    /// `node` (an inner node with one child) gives its place to `child`, which takes its share.
    private func replace(_ node: SplitNode, with child: SplitNode) {
        child.size = node.size
        if let parent = node.parent, let index = parent.children.firstIndex(where: { $0 === node }) {
            parent.children[index] = child
            child.parent = parent
        } else {
            root = child
            child.parent = nil
        }
        node.children = []
    }

    /// Folds single-child nodes and children that run the same way as their parent.
    private func normalize(_ node: SplitNode) {
        guard !node.isLeaf else { return }
        var flat: [SplitNode] = []
        for child in node.children {
            normalize(child)
            if !child.isLeaf, child.children.count == 1 {
                let only = child.children[0]
                only.size = child.size
                flat.append(only)
            } else if !child.isLeaf, child.axis == node.axis {
                for grandchild in child.children { grandchild.size *= child.size; flat.append(grandchild) }
            } else {
                flat.append(child)
            }
        }
        node.setChildren(flat)
        if node.parent == nil, node.children.count == 1 {
            let only = node.children[0]
            only.size = 1
            only.parent = nil
            root = only
        }
    }

    // MARK: Session

    var record: SplitRecord { SplitRecord(layout: layout?.rawValue, root: Self.record(root)) }

    private static func record(_ node: SplitNode) -> SplitNodeRecord {
        if let tab = node.tab { return SplitNodeRecord(tab: tab.id, axis: nil, size: Double(node.size), children: nil) }
        return SplitNodeRecord(tab: nil, axis: node.axis.rawValue, size: Double(node.size), children: node.children.map(record))
    }

    /// A saved group, with the tabs `lookup` still finds (at least two, each once).
    convenience init?(record: SplitRecord, id: UUID = UUID(), lookup: (UUID) -> Tab?) {
        var seen = Set<UUID>()
        func build(_ r: SplitNodeRecord, depth: Int) -> SplitNode? {
            guard depth < 8 else { return nil }
            let size = CGFloat(r.size.isFinite && r.size > 0 ? r.size : 1)
            if let id = r.tab {
                guard !seen.contains(id), let tab = lookup(id) else { return nil }
                seen.insert(id)
                return SplitNode(tab: tab, size: size)
            }
            let children = (r.children ?? []).compactMap { build($0, depth: depth + 1) }
            guard !children.isEmpty else { return nil }
            if children.count == 1 { children[0].size = size; return children[0] }
            return SplitNode(axis: SplitNode.Axis(rawValue: r.axis ?? "") ?? .row, children: children, size: size)
        }
        guard let root = build(record.root, depth: 0), root.leaves.count >= 2, root.leaves.count <= SplitManager.maxPanes else { return nil }
        root.size = 1
        self.init(id: id, root: root, layout: record.layout.flatMap(SplitLayout.init(rawValue:)))
        normalize(self.root)
    }
}

/// A split group as saved in the session (`WindowRecord.splits`).
struct SplitRecord: Codable, Equatable, Sendable {
    /// `SplitLayout` raw value; nil when arranged by hand.
    var layout: String?
    var root: SplitNodeRecord
}

struct SplitNodeRecord: Codable, Equatable, Sendable {
    /// A pane's tab; nil for a row or column.
    var tab: UUID?
    /// `SplitNode.Axis` raw value of a row or column.
    var axis: String?
    var size: Double
    var children: [SplitNodeRecord]?
}

extension SplitNodeRecord {
    /// The panes' tabs in reading order.
    var leafIDs: [UUID] { tab.map { [$0] } ?? (children ?? []).flatMap(\.leafIDs) }
}

extension BrowserModel {
    /// The other panes of `tab`'s split view, in reading order (none when it is in no split),
    /// from the window's split records (`SplitManager` keeps them current): what the Preloader
    /// wakes with a sleeping pane, since clicking one shows them all.
    func splitPartners(of tab: Tab) -> [Tab] {
        guard !splitRecords.isEmpty else { return [] }
        for record in splitRecords {
            let ids = record.root.leafIDs
            guard ids.contains(tab.id) else { continue }
            return ids.compactMap { $0 == tab.id ? nil : self.tab(id: $0) }
        }
        return []
    }

    /// `a` and `b` are panes of one split view.
    func inSameSplit(_ a: Tab?, _ b: Tab?) -> Bool {
        guard let a, let b, a !== b, !splitRecords.isEmpty else { return false }
        return splitPartners(of: a).contains { $0 === b }
    }
}
