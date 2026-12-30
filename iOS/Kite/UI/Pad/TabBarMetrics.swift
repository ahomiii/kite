import CoreGraphics

/// Tab widths of the iPad tab bar (Safari's compact tab bar): tabs share the bar equally;
/// when that gets too narrow the selected tab keeps a readable width and the others
/// shrink to a minimum, then the bar scrolls. Pure math, unit-tested.
struct TabBarMetrics: Equatable {
    /// Narrowest a background tab gets before the bar scrolls.
    var minWidth: CGFloat = 112
    /// The selected tab is at least this wide (or the whole bar if narrower).
    var selectedMinWidth: CGFloat = 196

    struct Widths: Equatable {
        var normal: CGFloat
        var selected: CGFloat
        /// Total width of all tabs (more than the bar's width: it scrolls).
        var content: CGFloat
    }

    /// Widths for `count` tabs in `available` points; `hasSelection`: one of them is the
    /// selected tab.
    func widths(count: Int, available: CGFloat, hasSelection: Bool = true) -> Widths {
        guard count > 0, available > 0 else { return Widths(normal: 0, selected: 0, content: 0) }
        let equal = available / CGFloat(count)
        if !hasSelection {
            let normal = max(equal, minWidth)
            return Widths(normal: normal, selected: normal, content: normal * CGFloat(count))
        }
        if count == 1 { return Widths(normal: available, selected: available, content: available) }
        if equal >= selectedMinWidth {
            return Widths(normal: equal, selected: equal, content: available)
        }
        let selected = min(selectedMinWidth, available)
        let rest = (available - selected) / CGFloat(count - 1)
        let normal = max(rest, minWidth)
        return Widths(normal: normal, selected: selected, content: selected + normal * CGFloat(count - 1))
    }

    /// Where tab `index` starts (x, from the bar's content origin).
    func origin(of index: Int, selectedIndex: Int?, widths: Widths) -> CGFloat {
        guard index > 0 else { return 0 }
        if let selectedIndex, selectedIndex < index {
            return widths.selected + widths.normal * CGFloat(index - 1)
        }
        return widths.normal * CGFloat(index)
    }

    /// The content offset that brings tab `index` fully into a bar `available` wide, with
    /// `margin` to spare (nil: already visible).
    func offsetToReveal(_ index: Int, selectedIndex: Int?, widths: Widths, available: CGFloat,
                        currentOffset: CGFloat, margin: CGFloat = 24) -> CGFloat? {
        guard widths.content > available else { return currentOffset == 0 ? nil : 0 }
        let start = origin(of: index, selectedIndex: selectedIndex, widths: widths)
        let width = index == selectedIndex ? widths.selected : widths.normal
        let maxOffset = widths.content - available
        var offset = currentOffset
        if start - margin < offset { offset = start - margin }
        else if start + width + margin > offset + available { offset = start + width + margin - available }
        offset = max(0, min(offset, maxOffset))
        return abs(offset - currentOffset) < 0.5 ? nil : offset
    }
}

/// The tab bar's geometry with pinned tabs: pinned tabs first, icon only, `pinnedWidth`
/// each; the other tabs share the rest by `TabBarMetrics`. Pure math, unit-tested.
struct PadTabGeometry: Equatable {
    static let pinnedWidth: CGFloat = 48

    let count: Int
    let pinned: Int
    let selected: Int?
    let widths: TabBarMetrics.Widths

    init(metrics: TabBarMetrics = TabBarMetrics(), count: Int, pinned: Int, selected: Int?, available: CGFloat) {
        let pinned = min(pinned, count)
        let selected = selected.flatMap { $0 < count ? $0 : nil }
        self.count = count
        self.pinned = pinned
        self.selected = selected
        let hasSelection = selected.map { $0 >= pinned } ?? false
        widths = metrics.widths(count: count - pinned, available: max(0, available - Self.pinnedWidth * CGFloat(pinned)),
                                hasSelection: hasSelection)
    }

    static let empty = PadTabGeometry(count: 0, pinned: 0, selected: nil, available: 0)

    private var pinnedTotal: CGFloat { Self.pinnedWidth * CGFloat(pinned) }
    var content: CGFloat { pinnedTotal + widths.content }

    /// Tab `index`'s x and width.
    func frame(at index: Int) -> (x: CGFloat, width: CGFloat) {
        if index < pinned { return (Self.pinnedWidth * CGFloat(index), Self.pinnedWidth) }
        let local = index - pinned
        let localSelected = selected.flatMap { $0 >= pinned ? $0 - pinned : nil }
        let x = TabBarMetrics().origin(of: local, selectedIndex: localSelected, widths: widths)
        return (pinnedTotal + x, local == localSelected ? widths.selected : widths.normal)
    }

    /// The index of the tab at `x` (clamped).
    func index(at x: CGFloat) -> Int {
        guard count > 0 else { return 0 }
        if x < pinnedTotal || pinned == count { return max(0, min(pinned - 1, Int(x / Self.pinnedWidth))) }
        var guess = pinned
        if widths.normal > 0 { guess = pinned + Int((x - pinnedTotal) / widths.normal) }
        guess = max(pinned, min(count - 1, guess))
        while guess > pinned, frame(at: guess).x > x { guess -= 1 }
        while guess < count - 1, frame(at: guess).x + frame(at: guess).width <= x { guess += 1 }
        return guess
    }

    /// The content offset that brings tab `index` fully into a bar `available` wide (nil:
    /// already visible).
    func offsetToReveal(_ index: Int, available: CGFloat, currentOffset: CGFloat, margin: CGFloat = 24) -> CGFloat? {
        guard content > available else { return currentOffset == 0 ? nil : 0 }
        let (start, width) = frame(at: index)
        var offset = currentOffset
        if start - margin < offset { offset = start - margin }
        else if start + width + margin > offset + available { offset = start + width + margin - available }
        offset = max(0, min(offset, content - available))
        return abs(offset - currentOffset) < 0.5 ? nil : offset
    }
}
