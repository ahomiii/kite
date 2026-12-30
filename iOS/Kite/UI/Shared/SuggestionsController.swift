import UIKit

/// What the iPhone address field suggests while the user types: Top Hit, the search
/// engine's suggestions, open tabs ("Switch to Tab"), bookmarks and history, and Find on
/// this page, as plain rows on the backdrop (Safari draws no cards here). The row Return
/// opens is highlighted. With nothing typed it shows Favorites (and Frequently Visited) as
/// a grid, like Safari. On wide windows the list keeps a readable width, centered.
/// Data comes from `DataSources.suggestions`, which may answer more than once per
/// keystroke (local results first, then the search engine's).
@MainActor
final class SuggestionsController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    unowned let browser: BrowserViewController
    private let backdrop = CAGradientLayer()
    private let table = UITableView(frame: .zero, style: .grouped)
    private let favoritesScroll = UIScrollView()
    private let favoritesHeader = StartPageSectionHeader("Favorites")
    private let favorites = SiteGridView()
    private let frequentHeader = StartPageSectionHeader("Frequently Visited")
    private let frequent = SiteGridView()

    /// The chrome opens what was picked (default: `SuggestionsController.open`).
    var onOpen: ((Suggestion) -> Void)?
    /// The arrow on a search row: puts the text in the field to refine it.
    var onFill: ((String) -> Void)?
    /// The first local result (inline completion in the field).
    var onTopHit: ((Suggestion?) -> Void)?
    /// The list was dragged (the chrome hides the keyboard, like Safari).
    var onDrag: (() -> Void)?
    /// "Find" on this page (default: the find navigator).
    var onFind: ((String) -> Void)?
    /// Clear of the bars and the keyboard.
    var contentInsets: UIEdgeInsets = .zero { didSet { if contentInsets != oldValue { applyInsets() } } }

    private struct Section {
        var title: String
        var rows: [Suggestion]
        /// "On This Page": one row that finds the typed text.
        var isFind = false
    }

    private var sections: [Section] = []
    private var text = ""
    private var generation = 0

    init(browser: BrowserViewController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.layer.addSublayer(backdrop)
        view.accessibilityIdentifier = "suggestions"
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.keyboardDismissMode = .none
        table.contentInsetAdjustmentBehavior = .never
        table.register(SuggestionCell.self, forCellReuseIdentifier: "s")
        table.separatorStyle = .none
        table.sectionHeaderTopPadding = 0
        table.sectionFooterHeight = 6
        table.estimatedRowHeight = 56
        table.rowHeight = UITableView.automaticDimension
        table.accessibilityIdentifier = "suggestionsList"
        view.addSubview(table)

        favoritesScroll.alwaysBounceVertical = true
        favoritesScroll.contentInsetAdjustmentBehavior = .never
        favoritesScroll.delegate = self
        for grid in [favorites, frequent] {
            grid.onOpen = { [weak self] item in
                self?.pick(Suggestion(kind: .bookmark, title: item.title, url: item.url))
            }
            grid.menu = { [weak self] item in self.map { SiteMenus.menu(for: item, browser: $0.browser) } }
        }
        frequent.maxRows = 2
        for subview: UIView in [favoritesHeader, favorites, frequentHeader, frequent] { favoritesScroll.addSubview(subview) }
        view.addSubview(favoritesScroll)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: SuggestionsController, _: UITraitCollection) in
            self.applyLook()
        }
        applyLook()
        update(text: "")
    }

    private var isPrivate: Bool { browser.store.isPrivate }

    private func applyLook() {
        view.overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        let traits = view.traitCollection
        backdrop.colors = isPrivate
            ? [Design.rgb(0x24252F).cgColor, Design.rgb(0x111218).cgColor]
            : [Design.backdropTop.resolvedColor(with: traits).cgColor, Design.backdropBottom.resolvedColor(with: traits).cgColor]
    }


    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.frame = view.bounds
        CATransaction.commit()
        let width = min(view.bounds.width, Design.phoneListMaxWidth)
        table.frame = CGRect(x: (view.bounds.width - width) / 2, y: 0, width: width, height: view.bounds.height)
        favoritesScroll.frame = view.bounds
        layoutFavorites()
    }

    private func applyInsets() {
        table.contentInset = UIEdgeInsets(top: contentInsets.top, left: 0, bottom: contentInsets.bottom, right: 0)
        table.verticalScrollIndicatorInsets = table.contentInset
        favoritesScroll.contentInset = table.contentInset
        favoritesScroll.verticalScrollIndicatorInsets = table.contentInset
        if isViewLoaded { view.setNeedsLayout() }
    }

    private func layoutFavorites() {
        let safe = view.safeAreaInsets
        let available = view.bounds.width - safe.left - safe.right
        let width = min(available - 40, 640)
        let x = safe.left + (available - width) / 2
        var y: CGFloat = 16
        for (header, grid) in [(favoritesHeader, favorites), (frequentHeader, frequent)] where !grid.items.isEmpty {
            let headerHeight = header.sizeThatFits(CGSize(width: width, height: 100)).height
            header.frame = CGRect(x: x, y: y, width: width, height: headerHeight)
            y += headerHeight + 12
            let gridHeight = grid.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            grid.frame = CGRect(x: x, y: y, width: width, height: gridHeight)
            y += gridHeight + 28
        }
        favoritesScroll.contentSize = CGSize(width: view.bounds.width, height: y)
    }

    // MARK: Updates

    /// New text in the field: asks the data layer, shows its answers as they come.
    func update(text: String) {
        loadViewIfNeeded()
        self.text = text
        generation += 1
        let current = generation
        applyLook()
        let empty = text.trimmingCharacters(in: .whitespaces).isEmpty
        favoritesScroll.isHidden = !empty
        table.isHidden = empty
        if empty {
            UITestSupport.applyDemoDataIfRequested()
            favorites.setItems(DataSources.favorites())
            favoritesHeader.isHidden = favorites.items.isEmpty
            frequent.setItems(isPrivate ? [] : DataSources.frequentlyVisited())
            frequentHeader.isHidden = frequent.items.isEmpty
            layoutFavorites()
            sections = []
            table.reloadData()
            onTopHit?(nil)
            return
        }
        DataSources.suggestions(text, browser.store) { [weak self] results in
            guard let self, self.generation == current else { return }
            self.show(results)
        }
    }

    private func show(_ results: [Suggestion]) {
        var top: [Suggestion] = [], tabs: [Suggestion] = [], local: [Suggestion] = [], search: [Suggestion] = []
        for suggestion in results {
            switch suggestion.kind {
            case .topHit: top.append(suggestion)
            case .openTab: tabs.append(suggestion)
            case .history, .bookmark, .readingList: local.append(suggestion)
            case .search: search.append(suggestion)
            }
        }
        var sections: [Section] = []
        if !top.isEmpty { sections.append(Section(title: "Top Hit", rows: top)) }
        if !search.isEmpty { sections.append(Section(title: "\(Preferences.shared.searchEngine.name) Suggestions", rows: Array(search.prefix(top.isEmpty ? 5 : 4)))) }
        if !tabs.isEmpty { sections.append(Section(title: "Switch to Tab", rows: Array(tabs.prefix(3)))) }
        if !local.isEmpty { sections.append(Section(title: "Bookmarks and History", rows: Array(local.prefix(6)))) }
        if let tab = browser.store.selected, !tab.isBlank, tab.hasWebView, !text.trimmingCharacters(in: .whitespaces).isEmpty {
            sections.append(Section(title: "On This Page", rows: [Suggestion(kind: .search, title: text, query: text)], isFind: true))
        }
        self.sections = sections
        table.reloadData()
        onTopHit?(top.first ?? local.first)
    }

    // MARK: Opening

    private func pick(_ suggestion: Suggestion) {
        KiteHaptics.light()
        if let onOpen { onOpen(suggestion) } else { Self.open(suggestion, in: browser) }
    }

    /// Opens a suggestion in `browser`'s selected tab (or switches to the open tab).
    static func open(_ suggestion: Suggestion, in browser: BrowserViewController) {
        let store = browser.store
        switch suggestion.kind {
        case .openTab:
            guard let id = suggestion.tabID, let target = store.tab(id: id) else { return }
            let leaving = store.selected
            store.select(target)
            // Switching away from an empty new tab closes it (Safari).
            if let leaving, leaving !== target, leaving.isBlank, !leaving.hasWebView { store.close(leaving) }
        case .search:
            let query = suggestion.query ?? suggestion.title
            // A search keyword (":g cats") still goes to its engine; anything else is a search,
            // never a URL, even when it looks like a host ("node.js").
            let url = SearchKeywords.match(query)?.url ?? Preferences.shared.searchEngine.searchURL(for: query)
            browser.navigate(url.absoluteString)
        default:
            if let url = suggestion.url { browser.navigate(url.absoluteString) } else { browser.navigate(suggestion.title) }
        }
    }

    // MARK: Table

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }

    func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        guard let header = view as? UITableViewHeaderFooterView else { return }
        var configuration = UIListContentConfiguration.groupedHeader()
        configuration.text = sections[section].title
        configuration.textProperties.font = Design.font(.subheadline, weight: .semibold)
        configuration.textProperties.color = Design.textSecondary
        configuration.textProperties.transform = .none
        configuration.directionalLayoutMargins.leading = 20
        header.contentConfiguration = configuration
        header.backgroundConfiguration = .clear()
    }

    func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? { nil }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "s", for: indexPath) as! SuggestionCell
        let section = sections[indexPath.section]
        let suggestion = section.rows[indexPath.row]
        let tint = isPrivate ? Design.privateAccent : Design.accent
        if section.isFind {
            cell.configureFind(text)
        } else {
            cell.configure(suggestion, typed: text, tint: tint)
        }
        // The row Return opens: the first one (Safari's highlight).
        cell.isDefault = indexPath.section == 0 && indexPath.row == 0
        cell.onFill = { [weak self] in self?.onFill?(suggestion.query ?? suggestion.title) }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let section = sections[indexPath.section]
        if section.isFind {
            if let onFind { onFind(text) } else { FindOnPage.present(in: browser, query: text) }
            return
        }
        pick(section.rows[indexPath.row])
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        let suggestion = sections[indexPath.section].rows[indexPath.row]
        guard !sections[indexPath.section].isFind, let url = suggestion.url else { return nil }
        let item = SiteItem(title: suggestion.title, url: url)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return SiteMenus.menu(for: item, browser: self.browser)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { onDrag?() }
}

/// One suggestion: the site's tile (or a symbol), the title with the typed part plain
/// and the rest bold, the address under it; search rows get Safari's fill arrow.
@MainActor
final class SuggestionCell: UITableViewCell {
    private let icon = SiteIconView()
    private let title = UILabel()
    private let detail = UILabel()
    private let fill = UIButton(type: .system)
    private let badge = UILabel()
    private let highlight = UIView()
    var onFill: (() -> Void)?
    /// The row Return opens: drawn highlighted, like Safari's.
    var isDefault = false { didSet { highlight.isHidden = !isDefault } }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .clear
        backgroundConfiguration = background
        highlight.backgroundColor = Design.fieldFill
        highlight.layer.cornerRadius = Design.fieldRadius + 2
        highlight.layer.cornerCurve = .continuous
        highlight.isHidden = true
        contentView.addSubview(highlight)
        let pressed = UIView()
        pressed.backgroundColor = Design.fieldFill
        pressed.layer.cornerRadius = Design.fieldRadius + 2
        pressed.layer.cornerCurve = .continuous
        selectedBackgroundView = PaddedBackground(pressed)
        icon.cornerFraction = 0.28
        title.font = Design.font(.body)
        title.adjustsFontForContentSizeCategory = true
        title.lineBreakMode = .byTruncatingTail
        detail.font = Design.font(.footnote)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = Design.textSecondary
        detail.lineBreakMode = .byTruncatingMiddle
        badge.font = Design.font(.caption1, weight: .semibold)
        badge.textColor = Design.textSecondary
        fill.setImage(Design.symbol("arrow.up.left", size: 15, weight: .medium), for: .normal)
        fill.tintColor = Design.textTertiary
        fill.accessibilityLabel = "Edit search"
        fill.addAction(UIAction { [weak self] _ in self?.onFill?() }, for: .primaryActionTriggered)
        for subview in [icon, title, detail, badge, fill] { contentView.addSubview(subview) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// "On This Page": Find "text".
    func configureFind(_ text: String) {
        icon.configure(symbol: "doc.text.magnifyingglass", tint: Design.textSecondary)
        title.attributedText = NSAttributedString(string: "Find \u{201C}\(text)\u{201D}",
                                                  attributes: [.font: Design.font(.body), .foregroundColor: Design.textPrimary])
        detail.text = nil
        badge.text = nil
        fill.isHidden = true
        accessibilityLabel = "Find \(text) on this page"
        setNeedsLayout()
    }

    func configure(_ suggestion: Suggestion, typed: String, tint: UIColor) {
        let isSearch = suggestion.kind == .search
        switch suggestion.kind {
        case .search: icon.configure(symbol: "magnifyingglass", tint: Design.textSecondary)
        case .openTab:
            if let url = suggestion.url { icon.configure(url: url, title: suggestion.title) }
            else { icon.configure(symbol: "square.on.square", tint: tint) }
        case .history where suggestion.url == nil: icon.configure(symbol: "clock", tint: Design.textSecondary)
        case .readingList where suggestion.url == nil: icon.configure(symbol: "eyeglasses", tint: tint)
        default: icon.configure(url: suggestion.url, title: suggestion.title)
        }
        let text = isSearch ? (suggestion.query ?? suggestion.title) : (suggestion.title.isEmpty ? (suggestion.url?.absoluteString ?? "") : suggestion.title)
        title.attributedText = Self.highlight(text, typed: typed, bold: isSearch)
        if isSearch {
            detail.text = nil
        } else if let url = suggestion.url {
            var shown = url.absoluteString
            for prefix in ["https://", "http://"] where shown.hasPrefix(prefix) { shown.removeFirst(prefix.count) }
            if shown.hasPrefix("www.") { shown.removeFirst(4) }
            if shown.hasSuffix("/") { shown.removeLast() }
            detail.text = shown
        } else {
            detail.text = nil
        }
        badge.text = suggestion.kind == .openTab ? "Switch to Tab" : (suggestion.kind == .readingList ? "Reading List" : nil)
        fill.isHidden = !isSearch
        accessibilityLabel = [badge.text, text, detail.text].compactMap { $0 }.joined(separator: ", ")
        setNeedsLayout()
    }

    /// Safari bolds what the suggestion adds to the typed text.
    static func highlight(_ text: String, typed: String, bold: Bool) -> NSAttributedString {
        let regular = Design.font(.body)
        let strong = Design.font(.body, weight: .semibold)
        let result = NSMutableAttributedString(string: text, attributes: [.font: bold ? strong : regular, .foregroundColor: Design.textPrimary])
        let lowerText = text.lowercased(), lowerTyped = typed.lowercased()
        if bold, !lowerTyped.isEmpty, lowerText.hasPrefix(lowerTyped) {
            result.addAttribute(.font, value: regular, range: NSRange(location: 0, length: (typed as NSString).length))
        } else if !bold, !lowerTyped.isEmpty, let range = lowerText.range(of: lowerTyped) {
            result.addAttribute(.font, value: strong, range: NSRange(range, in: text))
        }
        return result
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = contentView.bounds.height, w = contentView.bounds.width
        highlight.frame = contentView.bounds.insetBy(dx: 8, dy: 0)
        icon.frame = CGRect(x: 20, y: (h - 30) / 2, width: 30, height: 30)
        let right: CGFloat = fill.isHidden ? w - 20 : w - 54
        fill.frame = CGRect(x: w - 54, y: 0, width: 44, height: h)
        let badgeWidth = badge.text == nil ? 0 : badge.sizeThatFits(CGSize(width: 200, height: h)).width + 8
        badge.frame = CGRect(x: right - badgeWidth + 8, y: 0, width: badgeWidth - 8, height: h)
        let textX: CGFloat = 62
        let textWidth = right - textX - badgeWidth
        let titleHeight = ceil(title.font.lineHeight)
        if detail.text == nil {
            title.frame = CGRect(x: textX, y: (h - titleHeight) / 2, width: textWidth, height: titleHeight)
            detail.frame = .zero
        } else {
            let detailHeight = ceil(detail.font.lineHeight)
            let top = (h - titleHeight - detailHeight - 1) / 2
            title.frame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
            detail.frame = CGRect(x: textX, y: title.frame.maxY + 1, width: textWidth, height: detailHeight)
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let titleHeight = ceil(Design.font(.body).lineHeight)
        let detailHeight = detail.text == nil ? 0 : ceil(Design.font(.footnote).lineHeight) + 1
        return CGSize(width: size.width, height: max(52, titleHeight + detailHeight + 20))
    }

    override func systemLayoutSizeFitting(_ targetSize: CGSize, withHorizontalFittingPriority h: UILayoutPriority,
                                          verticalFittingPriority v: UILayoutPriority) -> CGSize {
        sizeThatFits(targetSize)
    }
}

/// A cell's pressed background, inset from the sides like the highlight.
private final class PaddedBackground: UIView {
    private let fill: UIView

    init(_ fill: UIView) {
        self.fill = fill
        super.init(frame: .zero)
        addSubview(fill)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = bounds.insetBy(dx: 8, dy: 0)
    }
}
