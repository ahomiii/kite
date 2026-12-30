import UIKit

/// Settings ▸ Addresses: the saved addresses, add / edit / delete.
@MainActor
final class AddressesViewController: UITableViewController {
    private var addresses: [SavedAddress] = []

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Addresses"
        navigationItem.largeTitleDisplayMode = .always
        let add = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.edit(nil) })
        add.accessibilityLabel = "Add Address"
        navigationItem.rightBarButtonItems = [add] + (navigationItem.rightBarButtonItems ?? [])   // a presenter's Done stays
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.accessibilityIdentifier = "addressesTable"
        tableView.cellLayoutMarginsFollowReadableWidth = true   // readable rows on an iPad or the Duo's inner display
        reload()
    }

    private func reload() {
        addresses = AutofillStore.shared.addresses
        tableView.reloadData()
        setNeedsUpdateContentUnavailableConfiguration()
    }

    override func updateContentUnavailableConfiguration(using state: UIContentUnavailableConfigurationState) {
        contentUnavailableConfiguration = addresses.isEmpty
            ? AutofillEmptyState.make(symbol: "house", title: "No Saved Addresses",
                                      text: "When you send a form with your address, Kite offers to save it here.",
                                      button: "Add Address") { [weak self] in self?.edit(nil) }
            : nil
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { addresses.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let address = addresses[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = address.name.isEmpty ? address.company : address.name
        content.secondaryText = address.summary
        content.secondaryTextProperties.color = Design.textSecondary
        content.textToSecondaryTextVerticalPadding = 3
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        edit(addresses[indexPath.row])
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let address = addresses[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in self?.delete(address, done: done) }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let address = addresses[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { _ in self?.edit(address) },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.delete(address) { _ in } },
            ])
        }
    }

    private func delete(_ address: SavedAddress, done: @escaping (Bool) -> Void) {
        AutofillConfirm.delete(address.name.isEmpty ? "Address" : address.name, from: self, done: done) { [weak self] in
            AutofillStore.shared.deleteAddress(address.id)
            self?.reload()
        }
    }

    private func edit(_ address: SavedAddress?) {
        let editor = AddressEditViewController(address: address)
        editor.onDone = { [weak self] in self?.reload() }
        AutofillForm.present(editor, from: self)
    }
}

/// Settings ▸ Payment Cards: locked until Face ID / the passcode, then the saved cards
/// (never their numbers), add / edit / delete. Locks again when the app goes to the background.
@MainActor
final class CardsViewController: UITableViewController {
    private var cards: [SavedCard] = []
    private var unlocked = false
    private var authenticating = false
    private var observer: NSObjectProtocol?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Payment Cards"
        navigationItem.largeTitleDisplayMode = .always
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.accessibilityIdentifier = "cardsTable"
        tableView.cellLayoutMarginsFollowReadableWidth = true   // readable rows on an iPad or the Duo's inner display
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock() }
        }
        update()
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !unlocked { unlock() }
    }

    private func unlock() {
        guard !authenticating else { return }
        authenticating = true
        PasswordAuth.authenticate("Show your saved payment cards", force: true) { [weak self] ok in
            guard let self else { return }
            authenticating = false
            unlocked = ok
            update()
        }
    }

    private func lock() {
        unlocked = false
        if presentedViewController != nil { dismiss(animated: false) }
        update()
    }

    private func update() {
        let add = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.edit(nil) })
        add.accessibilityLabel = "Add Card"
        let others = (navigationItem.rightBarButtonItems ?? []).filter { $0.accessibilityLabel != "Add Card" }
        navigationItem.rightBarButtonItems = unlocked ? [add] + others : others   // a presenter's Done stays
        cards = unlocked ? AutofillStore.shared.cards : []
        tableView.reloadData()
        setNeedsUpdateContentUnavailableConfiguration()
    }

    override func updateContentUnavailableConfiguration(using state: UIContentUnavailableConfigurationState) {
        if !unlocked {
            contentUnavailableConfiguration = AutofillEmptyState.make(symbol: "lock.fill", title: "Cards Are Locked",
                text: "Unlock with Face ID or your passcode to see your saved cards.", button: "Unlock", tinted: true) { [weak self] in self?.unlock() }
        } else if cards.isEmpty {
            contentUnavailableConfiguration = AutofillEmptyState.make(symbol: "creditcard", title: "No Saved Cards",
                text: "When you pay with a card, Kite offers to save it here.", button: "Add Card") { [weak self] in self?.edit(nil) }
        } else {
            contentUnavailableConfiguration = nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { cards.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let card = cards[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = card.title
        let expired = Self.isExpired(card)
        let expiry = card.expiry.isEmpty ? "" : (expired ? "Expired " : "Expires ") + card.expiry
        content.secondaryText = [card.name, expiry].filter { !$0.isEmpty }.joined(separator: " · ")
        content.secondaryTextProperties.color = expired ? .systemRed : Design.textSecondary
        content.textToSecondaryTextVerticalPadding = 3
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    static func isExpired(_ card: SavedCard, now: Date = Date()) -> Bool {
        guard card.month > 0, card.year > 0 else { return false }
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: now)
        return (card.year, card.month) < (today.year ?? 0, today.month ?? 0)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        edit(cards[indexPath.row])
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let card = cards[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in self?.delete(card, done: done) }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let card = cards[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { _ in self?.edit(card) },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.delete(card) { _ in } },
            ])
        }
    }

    private func delete(_ card: SavedCard, done: @escaping (Bool) -> Void) {
        AutofillConfirm.delete(card.title, from: self, done: done) { [weak self] in
            AutofillStore.shared.deleteCard(card.id)
            self?.update()
        }
    }

    private func edit(_ card: SavedCard?) {
        let editor = CardEditViewController(card: card)
        editor.onDone = { [weak self] in self?.update() }
        AutofillForm.present(editor, from: self)
    }
}

@MainActor
private enum AutofillEmptyState {
    static func make(symbol: String, title: String, text: String, button: String, tinted: Bool = false,
                     action: @escaping () -> Void) -> UIContentUnavailableConfiguration {
        var config = UIContentUnavailableConfiguration.empty()
        config.image = Design.symbol(symbol, size: 40, weight: .light)
        config.imageProperties.tintColor = tinted ? Design.accent : Design.textTertiary
        config.text = title
        config.textProperties.font = Design.font(.title3, weight: .semibold)
        config.secondaryText = text
        var buttonConfig = tinted ? UIButton.Configuration.filled() : UIButton.Configuration.plain()
        buttonConfig.title = button
        buttonConfig.cornerStyle = .capsule
        if tinted { buttonConfig.baseBackgroundColor = Design.accent } else { buttonConfig.baseForegroundColor = Design.accent }
        config.button = buttonConfig
        config.buttonProperties.primaryAction = UIAction { _ in action() }
        return config
    }
}

@MainActor
private enum AutofillConfirm {
    /// As on the Mac: "Delete …? Kite no longer fills it into forms."
    static func delete(_ name: String, from controller: UIViewController, done: @escaping (Bool) -> Void, delete: @escaping () -> Void) {
        let alert = UIAlertController(title: "Delete \(name)?", message: "Kite no longer fills it into forms.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false) })
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in delete(); done(true) })
        controller.present(alert, animated: true)
    }
}

// MARK: - Editors

/// A form of labelled text fields (Contacts' layout: the label in front, the value after
/// it), Cancel and Save, and a Delete row when editing.
@MainActor
class AutofillForm: UITableViewController, UITextFieldDelegate {
    struct Field {
        let label: String
        let field: UITextField
    }

    var onDone: (() -> Void)?
    private(set) var sections: [[Field]] = []
    private var deleteTitle: String?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    static func present(_ form: AutofillForm, from controller: UIViewController) {
        let navigation = UINavigationController(rootViewController: form)
        navigation.view.tintColor = Design.accent
        navigation.modalPresentationStyle = .formSheet
        controller.present(navigation, animated: true)
    }

    func configure(title: String, sections: [[Field]], deleteTitle: String?) {
        self.title = title
        self.sections = sections
        self.deleteTitle = deleteTitle
        let all = sections.flatMap { $0 }.map(\.field)
        for (index, field) in all.enumerated() {
            field.font = Design.font(.body)
            field.adjustsFontForContentSizeCategory = true
            field.clearButtonMode = field is PickerField ? .never : .whileEditing   // a wheel has nothing to clear
            field.delegate = self
            field.returnKeyType = index == all.count - 1 ? .done : .next
            field.addTarget(self, action: #selector(changed), for: .editingChanged)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        let save = UIBarButtonItem(systemItem: .save, primaryAction: UIAction { [weak self] _ in self?.save() })
        save.style = .done
        navigationItem.rightBarButtonItem = save
        tableView.register(FieldCell.self, forCellReuseIdentifier: "field")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "delete")
        tableView.keyboardDismissMode = .interactive
        tableView.cellLayoutMarginsFollowReadableWidth = true
        isModalInPresentation = true   // a swipe down never drops what was typed
        changed()
    }

    @objc func changed() { navigationItem.rightBarButtonItem?.isEnabled = isValid }

    var isValid: Bool { true }
    func save() {}
    func delete() {}

    func finish() {
        onDone?()
        dismiss(animated: true)
    }

    func fail(_ message: String) {
        let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let all = sections.flatMap { $0 }.map(\.field)
        if let index = all.firstIndex(of: textField), index + 1 < all.count { all[index + 1].becomeFirstResponder() } else { textField.resignFirstResponder() }
        return true
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count + (deleteTitle == nil ? 0 : 1) }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section < sections.count ? sections[section].count : 1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard indexPath.section < sections.count else {
            let cell = tableView.dequeueReusableCell(withIdentifier: "delete", for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = deleteTitle
            content.textProperties.color = .systemRed
            content.textProperties.alignment = .center
            cell.contentConfiguration = content
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "field", for: indexPath) as! FieldCell
        let width = sections.flatMap { $0 }.map { ($0.label as NSString).size(withAttributes: [.font: Design.font(.body)]).width }.max() ?? 80
        cell.show(sections[indexPath.section][indexPath.row], labelWidth: min(ceil(width), 150))
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section < sections.count else {
            let sheet = UIAlertController(title: nil, message: "Kite no longer fills it into forms.", preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: deleteTitle, style: .destructive) { [weak self] _ in self?.delete() })
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
            present(sheet, animated: true)
            return
        }
        sections[indexPath.section][indexPath.row].field.becomeFirstResponder()
    }

    private final class FieldCell: UITableViewCell {
        private let label = UILabel()
        private var labelWidth: NSLayoutConstraint?
        private weak var field: UITextField?

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            label.font = Design.font(.body)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = Design.textPrimary
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
            let margins = contentView.layoutMarginsGuide
            labelWidth = label.widthAnchor.constraint(equalToConstant: 100)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                labelWidth!,
                contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            ])
        }

        required init?(coder: NSCoder) { fatalError() }

        func show(_ item: Field, labelWidth width: CGFloat) {
            label.text = item.label
            labelWidth?.constant = width
            field?.removeFromSuperview()
            let field = item.field
            self.field = field
            field.accessibilityLabel = item.label
            field.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12),
                field.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
                field.topAnchor.constraint(equalTo: contentView.topAnchor),
                field.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            ])
        }
    }
}

/// A text field that picks from a wheel instead of the keyboard (country, expiry).
@MainActor
final class PickerField: UITextField, UIPickerViewDataSource, UIPickerViewDelegate {
    /// Each wheel's (value, title) rows.
    var wheels: [[(value: String, title: String)]] = [] { didSet { picker.reloadAllComponents() } }
    var format: ([String]) -> String = { $0.joined(separator: " ") }
    /// The values an empty field opens on (this month for an expiry), else each wheel's first row.
    var start: [String] = []
    private(set) var values: [String] = []
    private let picker = UIPickerView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        picker.dataSource = self
        picker.delegate = self
        inputView = picker
        tintColor = .clear   // no caret: nothing to type
        inputAssistantItem.leadingBarButtonGroups = []   // nor undo or paste above the wheel on an iPad
        inputAssistantItem.trailingBarButtonGroups = []
    }

    required init?(coder: NSCoder) { fatalError() }

    func select(_ values: [String]) {
        self.values = values
        for (index, value) in values.enumerated() where index < wheels.count {
            if let row = wheels[index].firstIndex(where: { $0.value == value }) { picker.selectRow(row, inComponent: index, animated: false) }
        }
        text = values.allSatisfy(\.isEmpty) ? "" : format(values)
    }

    override func becomeFirstResponder() -> Bool {
        // Opening an empty wheel picks what it shows (the first row would look chosen and isn't).
        let opened = super.becomeFirstResponder()
        if opened, values.allSatisfy(\.isEmpty) {
            select(wheels.indices.map { index in
                index < start.count && wheels[index].contains(where: { $0.value == start[index] })
                    ? start[index] : wheels[index][picker.selectedRow(inComponent: index)].value
            })
            sendActions(for: .editingChanged)
        }
        return opened
    }

    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    func numberOfComponents(in pickerView: UIPickerView) -> Int { wheels.count }
    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int { wheels[component].count }
    func pickerView(_ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int) -> String? { wheels[component][row].title }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        var values = wheels.indices.map { wheels[$0][pickerView.selectedRow(inComponent: $0)].value }
        values[component] = wheels[component][row].value
        select(values)
        sendActions(for: .editingChanged)
    }
}

/// Add or edit an address: the Mac's fields, the name in the country's order.
@MainActor
final class AddressEditViewController: AutofillForm {
    private let original: SavedAddress?
    private let given = UITextField(), family = UITextField(), company = UITextField()
    private let street = UITextField(), line2 = UITextField(), postal = UITextField(), city = UITextField(), region = UITextField()
    private let country = PickerField()
    private let phone = UITextField(), email = UITextField()

    init(address: SavedAddress?) {
        original = address
        super.init()
        let a = address ?? SavedAddress(fields: [:])
        given.text = a.given
        family.text = a.family
        company.text = a.company
        let lines = a.street.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        street.text = lines.first
        line2.text = lines.dropFirst().joined(separator: ", ")
        postal.text = a.postal
        city.text = a.city
        region.text = a.region
        phone.text = a.phone
        email.text = a.email

        given.textContentType = .givenName
        family.textContentType = .familyName
        company.textContentType = .organizationName
        street.textContentType = .streetAddressLine1
        line2.textContentType = .streetAddressLine2
        postal.textContentType = .postalCode
        postal.autocapitalizationType = .allCharacters
        city.textContentType = .addressCity
        region.textContentType = .addressState
        phone.textContentType = .telephoneNumber
        phone.keyboardType = .phonePad
        email.textContentType = .emailAddress
        email.keyboardType = .emailAddress
        email.autocapitalizationType = .none
        email.autocorrectionType = .no
        for field in [given, family, company, street, line2, city, region] { field.autocapitalizationType = .words }

        let names = Locale.current
        country.wheels = [[("", "")] + AutofillStore.codes.map { ($0, names.localizedString(forRegionCode: $0) ?? $0) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }]
        country.format = { names.localizedString(forRegionCode: $0[0]) ?? $0[0] }
        country.select([address?.country ?? Locale.current.region?.identifier ?? ""])

        // Family name first where the country writes names that way (the store's own rule).
        let probe = SavedAddress(fields: ["given": "g", "family": "f", "country": country.values.first ?? ""])
        let nameFields = [Field(label: "First Name", field: given), Field(label: "Last Name", field: family)]
        configure(title: address == nil ? "New Address" : "Edit Address", sections: [
            (probe.name == "f g" ? nameFields.reversed() : nameFields) + [Field(label: "Company", field: company)],
            [Field(label: "Street", field: street), Field(label: "Apt, Suite", field: line2), Field(label: "Postal Code", field: postal),
             Field(label: "City", field: city), Field(label: "Region", field: region), Field(label: "Country", field: country)],
            [Field(label: "Phone", field: phone), Field(label: "Email", field: email)],
        ], deleteTitle: address == nil ? nil : "Delete Address")
    }

    required init?(coder: NSCoder) { fatalError() }

    private func value(_ field: UITextField) -> String { (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    private var address: SavedAddress {
        let line2 = value(line2)
        return SavedAddress(id: original?.id ?? UUID(), fields: [
            "given": value(given), "family": value(family), "org": value(company),
            "street": line2.isEmpty ? value(street) : value(street) + "\n" + line2,
            "postal": value(postal), "city": value(city), "region": value(region), "country": country.values.first ?? "",
            "tel": value(phone), "email": value(email)])
    }

    /// As on the Mac: at least a name and a street address.
    override var isValid: Bool { !address.name.isEmpty && !value(street).isEmpty }

    override func save() {
        guard isValid else { return }
        AutofillStore.shared.save(address) ? finish() : fail("Couldn’t Save the Address")
    }

    override func delete() {
        if let original { AutofillStore.shared.deleteAddress(original.id) }
        finish()
    }
}

/// Add or edit a card: number (never shown again once saved), name, expiry. The security
/// code has no field: it is never saved.
@MainActor
final class CardEditViewController: AutofillForm {
    private let original: SavedCard?
    private let number = UITextField(), name = UITextField()
    private let expiry = PickerField()

    init(card: SavedCard?) {
        original = card
        super.init()
        number.keyboardType = .numberPad
        number.textContentType = .creditCardNumber
        number.placeholder = card.map { "•••• \($0.last4)" } ?? "Required"
        number.font = .monospacedDigitSystemFont(ofSize: Design.font(.body).pointSize, weight: .regular)
        number.addTarget(self, action: #selector(formatNumber), for: .editingChanged)
        number.addTarget(self, action: #selector(checkNumber), for: .editingDidEnd)
        name.textContentType = .name
        name.autocapitalizationType = .words
        name.text = card?.name
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: Date())
        let year = today.year ?? 2026
        let years = Set((card?.year).map { [$0] } ?? []).union(year..<(year + 20)).filter { $0 > 0 }.sorted()
        expiry.wheels = [(1...12).map { (String($0), String(format: "%02d", $0)) }, years.map { (String($0), String($0)) }]
        expiry.format = { String(format: "%02d/%02d", Int($0[0]) ?? 0, (Int($0[1]) ?? 0) % 100) }
        expiry.placeholder = "MM/YY"
        expiry.start = [String(today.month ?? 1), String(year)]
        if let card, card.month > 0, card.year > 0 { expiry.select([String(card.month), String(card.year)]) }
        configure(title: card == nil ? "New Card" : "Edit Card", sections: [
            [Field(label: "Card Number", field: number), Field(label: "Name on Card", field: name), Field(label: "Expires", field: expiry)],
        ], deleteTitle: card == nil ? nil : "Delete Card")
    }

    required init?(coder: NSCoder) { fatalError() }

    private var digits: String { SavedCard.digits(number.text ?? "") }

    /// Groups of four as you type (American Express: 4, 6, 5).
    @objc private func formatNumber() {
        let digits = String(digits.prefix(19))
        let groups = SavedCard.network(of: digits) == "American Express" ? [4, 6, 5] : [4, 4, 4, 4, 3]
        var parts: [String] = [], rest = Substring(digits)
        for size in groups where !rest.isEmpty {
            parts.append(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        let text = parts.joined(separator: " ")
        if number.text != text { number.text = text }
        number.textColor = Design.textPrimary
    }

    @objc private func checkNumber() {
        number.textColor = digits.isEmpty || SavedCard.isValid(digits) ? Design.textPrimary : .systemRed
    }

    /// A new card needs a valid number; an edited one keeps its number when the field is left empty.
    override var isValid: Bool { digits.isEmpty ? original != nil : SavedCard.isValid(digits) }

    override func save() {
        guard isValid else { return }
        var card = original ?? SavedCard()
        card.name = String((name.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        if expiry.values.count == 2 { AutofillManager.setExpiry(&card, Int(expiry.values[0]) ?? 0, Int(expiry.values[1]) ?? 0) }
        navigationItem.rightBarButtonItem?.isEnabled = false
        AutofillStore.shared.save(card, number: digits.isEmpty ? nil : digits) { [weak self] ok in
            guard let self else { return }
            if ok { finish() } else { changed(); fail("Couldn’t Save the Card in Your Keychain") }
        }
    }

    override func delete() {
        if let original { AutofillStore.shared.deleteCard(original.id) }
        finish()
    }
}
