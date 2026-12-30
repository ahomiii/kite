import UIKit

/// Safari's Privacy Report, in Kite's look: what the ad blocker stopped in the last 30
/// days (normal tabs), the trackers it stopped most and the sites they were on.
@MainActor
final class PrivacyReportViewController: UITableViewController {
    private enum Section: Int, CaseIterable { case trackers, sites }
    private var summary = PrivacyReportStore.Summary()

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Privacy Report"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        reload()
        Task { @MainActor [weak self] in
            await PrivacyReportStore.shared.settle()
            self?.reload()
        }
    }

    private func reload() {
        summary = PrivacyReportStore.shared.summary(limit: 20)
        tableView.tableHeaderView = makeHeader()
        tableView.reloadData()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let header = tableView.tableHeaderView else { return }
        let size = header.systemLayoutSizeFitting(CGSize(width: tableView.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                                                  withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        if abs(header.frame.height - size.height) > 0.5 {
            header.frame.size = CGSize(width: tableView.bounds.width, height: size.height)
            tableView.tableHeaderView = header
        }
    }

    private func makeHeader() -> UIView {
        let header = UIView()
        let intro = UILabel()
        intro.font = Design.font(.subheadline)
        intro.textColor = Design.textSecondary
        intro.numberOfLines = 0
        intro.adjustsFontForContentSizeCategory = true
        intro.text = "In the last 30 days, Kite stopped these ads and trackers from loading on the websites you visited."
        let tiles = UIStackView(arrangedSubviews: [
            tile(value: summary.last30Days, label: "Trackers Prevented", symbol: "shield.lefthalf.filled"),
            tile(value: summary.sites, label: "Websites Protected", symbol: "globe"),
        ])
        tiles.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
        tiles.distribution = .fillEqually
        tiles.spacing = 12
        let lifetime = UILabel()
        lifetime.font = Design.font(.footnote)
        lifetime.textColor = Design.textSecondary
        lifetime.adjustsFontForContentSizeCategory = true
        lifetime.numberOfLines = 0
        lifetime.text = "Last 7 days: \(summary.last7Days.formatted()) · Since you installed Kite: \(max(WebEngine.shared.blocker.totalBlocked, summary.last30Days).formatted())"
        let stack = UIStackView(arrangedSubviews: [tiles, intro, lifetime])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(stack)
        let margin = tableView.layoutMargins.left > 0 ? tableView.layoutMargins.left : 20
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -margin),
        ])
        header.frame.size = CGSize(width: tableView.bounds.width, height: 200)
        return header
    }

    private func tile(value: Int, label: String, symbol: String) -> UIView {
        let tile = UIView()
        tile.backgroundColor = Design.tileFill
        tile.layer.cornerRadius = Design.tileRadius
        tile.layer.cornerCurve = .continuous
        tile.layer.borderWidth = 1
        tile.layer.borderColor = Design.tileStroke.resolvedColor(with: traitCollection).cgColor
        let icon = UIImageView(image: Design.symbol(symbol, size: 15, weight: .semibold))
        icon.tintColor = Design.shield
        let number = UILabel()
        number.text = value.formatted()
        number.font = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: Design.rounded(34, weight: .bold))
        number.adjustsFontForContentSizeCategory = true
        number.textColor = Design.textPrimary
        number.adjustsFontSizeToFitWidth = true
        number.minimumScaleFactor = 0.5
        let caption = UILabel()
        caption.text = label
        caption.font = Design.font(.footnote, weight: .medium)
        caption.adjustsFontForContentSizeCategory = true
        caption.textColor = Design.textSecondary
        caption.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [icon, number, caption])
        stack.axis = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -12),
        ])
        tile.isAccessibilityElement = true
        tile.accessibilityLabel = "\(label): \(value.formatted())"
        return tile
    }

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    private func entries(_ section: Int) -> [PrivacyReportStore.Summary.Entry] {
        Section(rawValue: section) == .trackers ? summary.topTrackers : summary.topSites
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(entries(section).count, 1)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        Section(rawValue: section) == .trackers ? "Most Blocked Trackers" : "Websites"
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.selectionStyle = .none
        let list = entries(indexPath.section)
        var content = UIListContentConfiguration.valueCell()
        if list.isEmpty {
            content = UIListContentConfiguration.cell()
            content.text = "Nothing blocked yet"
            content.textProperties.color = .secondaryLabel
        } else {
            let entry = list[indexPath.row]
            content.text = entry.name
            content.secondaryText = entry.count.formatted()
            content.image = UIImage(systemName: indexPath.section == Section.trackers.rawValue ? "eye.slash" : "globe")
            content.imageProperties.tintColor = indexPath.section == Section.trackers.rawValue ? Design.shield : .secondaryLabel
            cell.accessibilityLabel = "\(entry.name), \(entry.count) blocked"
        }
        cell.contentConfiguration = content
        return cell
    }
}
