import UIKit

/// The list in the iPad address field's panel while editing (Safari's suggestions):
/// `DataSources.suggestions` for the text; Favorites and Frequently Visited while the
/// field is empty. Arrow keys move the highlight, Return opens it. `PadChrome` draws the
/// panel (the field's glass) around it.
@MainActor
final class PadSuggestionsView: UIView, UITableViewDataSource, UITableViewDelegate {
    struct Section {
        var title: String?
        var items: [Suggestion]
    }

    var onPick: ((Suggestion) -> Void)?
    /// The panel wants a different height (results arrived).
    var onResize: (() -> Void)?

    private let table = UITableView(frame: .zero, style: .plain)
    private(set) var sections: [Section] = []
    private(set) var highlighted: IndexPath?
    private var generation = 0
    private var query = ""

    static let rowHeight: CGFloat = 50
    static let headerHeight: CGFloat = 30

    override init(frame: CGRect) {
        super.init(frame: frame)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.rowHeight = Self.rowHeight
        table.sectionHeaderTopPadding = 0
        table.dataSource = self
        table.delegate = self
        table.register(PadSuggestionCell.self, forCellReuseIdentifier: "row")
        table.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        table.accessibilityIdentifier = "suggestions"
        table.keyboardDismissMode = .none
        table.contentInsetAdjustmentBehavior = .never
        addSubview(table)
        accessibilityViewIsModal = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        table.frame = bounds
    }

    var isEmpty: Bool { sections.allSatisfy { $0.items.isEmpty } }

    /// Height that shows every row (capped by the caller).
    var preferredHeight: CGFloat {
        sections.reduce(12) { total, section in
            total + (section.items.isEmpty ? 0 : CGFloat(section.items.count) * Self.rowHeight + (section.title == nil ? 0 : Self.headerHeight))
        }
    }

    /// The tallest list up to `maximum` that ends on a whole row (never a row cut in half
    /// at the panel's edge, never a header without its first row); the rest scrolls.
    func fittingHeight(_ maximum: CGFloat) -> CGFloat {
        let preferred = preferredHeight
        guard preferred > maximum else { return preferred }
        // A list that scrolls ends exactly on a row's edge (the chrome puts the list 4 points
        // under the field): the slack a whole list has under its last row would show the top
        // of the next one.
        var total: CGFloat = 4
        for section in sections where !section.items.isEmpty {
            let header = section.title == nil ? 0 : Self.headerHeight
            if total + header + Self.rowHeight > maximum { break }
            total += header
            var fitted = 0
            for _ in section.items where total + Self.rowHeight <= maximum { total += Self.rowHeight; fitted += 1 }
            if fitted < section.items.count { break }
        }
        // At least one row, even in a very short window.
        return max(total, 4 + (sections.first { !$0.items.isEmpty }?.title == nil ? 0 : Self.headerHeight) + Self.rowHeight)
    }

    // MARK: Content

    func update(text: String, store: TabStore) {
        generation += 1
        let current = generation
        query = text
        if text.isEmpty {
            let favorites = DataSources.favorites().prefix(6).map { Suggestion(kind: .bookmark, title: $0.title, url: $0.url) }
            let frequent = DataSources.frequentlyVisited().prefix(4).map { Suggestion(kind: .history, title: $0.title, url: $0.url) }
            show([Section(title: "Favorites", items: favorites), Section(title: "Frequently Visited", items: frequent)])
            return
        }
        DataSources.suggestions(text, store) { [weak self] results in
            guard let self, self.generation == current else { return }
            self.show([Section(title: nil, items: results)])
        }
    }

    private func show(_ sections: [Section]) {
        self.sections = sections.filter { !$0.items.isEmpty }
        // Safari: the top hit is preselected (Return opens it).
        if let first = self.sections.first?.items.first, first.kind == .topHit { highlighted = IndexPath(row: 0, section: 0) }
        else { highlighted = nil }
        table.reloadData()
        onResize?()
    }

    func clear() {
        generation += 1
        sections = []
        highlighted = nil
        table.reloadData()
    }

    var highlightedSuggestion: Suggestion? {
        guard let highlighted, highlighted.section < sections.count,
              highlighted.row < sections[highlighted.section].items.count else { return nil }
        return sections[highlighted.section].items[highlighted.row]
    }

    /// ↑ / ↓ from the keyboard.
    func moveHighlight(by delta: Int) {
        let flat = sections.enumerated().flatMap { section, content in content.items.indices.map { IndexPath(row: $0, section: section) } }
        guard !flat.isEmpty else { return }
        let current = highlighted.flatMap { flat.firstIndex(of: $0) }
        let next: Int? = switch (current, delta > 0) {
        case (nil, true): 0
        case (nil, false): flat.count - 1
        case (let index?, true): index + 1 < flat.count ? index + 1 : index
        case (let index?, false): index > 0 ? index - 1 : nil
        }
        let previous = highlighted
        highlighted = next.map { flat[$0] }
        table.reloadRows(at: [previous, highlighted].compactMap { $0 }, with: .none)
        if let highlighted { table.scrollToRow(at: highlighted, at: .none, animated: false) }
    }

    // MARK: Table

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath) as! PadSuggestionCell
        cell.configure(sections[indexPath.section].items[indexPath.row], query: query, highlighted: indexPath == highlighted)
        return cell
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        sections[section].title == nil ? 0 : Self.headerHeight
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let title = sections[section].title else { return nil }
        let label = UILabel()
        label.text = title
        label.font = Design.font(.footnote, weight: .semibold)
        label.textColor = Design.textSecondary
        let container = UIView()
        container.addSubview(label)
        label.frame = CGRect(x: 20, y: 8, width: 400, height: 18)
        label.autoresizingMask = [.flexibleWidth]
        return container
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        onPick?(sections[indexPath.section].items[indexPath.row])
    }
}

@MainActor
final class PadSuggestionCell: UITableViewCell {
    private let iconTile = UIView()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let highlight = UIView()
    private var iconInset: CGFloat = 0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        highlight.layer.cornerRadius = 12
        highlight.layer.cornerCurve = .continuous
        contentView.addSubview(highlight)
        iconTile.layer.cornerRadius = 8
        iconTile.layer.cornerCurve = .continuous
        iconTile.backgroundColor = Design.fieldFill
        contentView.addSubview(iconTile)
        icon.contentMode = .center
        icon.layer.cornerRadius = 4
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        iconTile.addSubview(icon)
        titleLabel.font = Design.font(.body)
        titleLabel.adjustsFontForContentSizeCategory = true
        contentView.addSubview(titleLabel)
        detailLabel.font = Design.font(.footnote)
        detailLabel.textColor = Design.textSecondary
        detailLabel.adjustsFontForContentSizeCategory = true
        contentView.addSubview(detailLabel)
        addInteraction(UIPointerInteraction(delegate: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ suggestion: Suggestion, query: String, highlighted: Bool) {
        let symbol: String
        var detail: String? = suggestion.url.map { Self.shortURL($0) }
        switch suggestion.kind {
        case .search: symbol = "magnifyingglass"; detail = nil
        case .topHit: symbol = "arrow.up.forward.app"
        case .history: symbol = "clock"
        case .bookmark: symbol = "book"
        case .openTab: symbol = "square.on.square"; detail = "Switch to Tab" + (detail.map { " · \($0)" } ?? "")
        case .readingList: symbol = "eyeglasses"
        }
        let title = suggestion.title.isEmpty ? (suggestion.url?.host ?? suggestion.query ?? "") : suggestion.title
        let base: UIColor = highlighted ? Design.onAccent : Design.textPrimary
        let attributed = NSMutableAttributedString(string: title, attributes: [.foregroundColor: base, .font: Design.font(.body)])
        if !query.isEmpty, let range = title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed.addAttribute(.font, value: Design.font(.body, weight: .semibold), range: NSRange(range, in: title))
        }
        titleLabel.attributedText = attributed
        detailLabel.text = detail
        detailLabel.textColor = highlighted ? Design.onAccent.withAlphaComponent(0.8) : Design.textSecondary
        highlight.backgroundColor = highlighted ? Design.accent : .clear
        if suggestion.kind == .search || suggestion.url == nil {
            icon.image = Design.symbol(symbol, size: 14, weight: .semibold)
            icon.contentMode = .center
            iconInset = 0
            icon.tintColor = highlighted ? Design.onAccent : Design.textSecondary
            iconTile.backgroundColor = highlighted ? Design.onAccent.withAlphaComponent(0.2) : Design.fieldFill
        } else {
            icon.image = TabIcons.icon(url: suggestion.url, title: title, size: 20)
            icon.contentMode = .scaleAspectFit
            iconInset = 5
            iconTile.backgroundColor = .clear
        }
        accessibilityLabel = [title, detail].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = highlighted ? [.button, .selected] : .button
        setNeedsLayout()
    }

    static func shortURL(_ url: URL) -> String {
        var text = (url.host ?? "") + url.path
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        return text.isEmpty ? url.absoluteString : text
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        highlight.frame = bounds.insetBy(dx: 8, dy: 2)
        iconTile.frame = CGRect(x: 18, y: (bounds.height - 30) / 2, width: 30, height: 30)
        icon.frame = iconTile.bounds.insetBy(dx: iconInset, dy: iconInset)
        let x = iconTile.frame.maxX + 12
        let width = bounds.width - x - 20
        if detailLabel.text?.isEmpty == false {
            titleLabel.frame = CGRect(x: x, y: bounds.height / 2 - 19, width: width, height: 21)
            detailLabel.frame = CGRect(x: x, y: bounds.height / 2 + 2, width: width, height: 17)
            detailLabel.isHidden = false
        } else {
            titleLabel.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            detailLabel.isHidden = true
        }
    }
}
