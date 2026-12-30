import UIKit
import UniformTypeIdentifiers

/// Settings ▸ Passwords: locked until Face ID / passcode, then the saved logins by site
/// (A–Z with an index), search, swipe to delete, context menu copy, add, CSV import and
/// export; a site's detail with reveal / copy / edit / delete. Locks again when the app
/// goes to the background.
@MainActor
final class PasswordsViewController: UITableViewController, UISearchResultsUpdating, UIDocumentPickerDelegate {
    private var unlocked = false
    private var authenticating = false
    private var sections: [(letter: String, logins: [Login])] = []
    private var neverSaved: [String] = []
    private var searchText = ""
    private let searchController = UISearchController(searchResultsController: nil)
    private var observers: [NSObjectProtocol] = []
    /// The plain-text CSV handed to the Files picker; deleted once the picker closes.
    private var exportFolder: URL?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Passwords"
        navigationItem.largeTitleDisplayMode = .always
        tableView.register(LibraryCell.self, forCellReuseIdentifier: LibraryCell.reuseID)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "plain")
        tableView.accessibilityIdentifier = "passwordsTable"
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "Search Passwords"
        searchController.searchBar.autocapitalizationType = .none
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .passwordsDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lock() }
            },
        ]
        updateLockState()
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !unlocked { unlock() }
    }

    // MARK: Lock

    private func unlock() {
        guard !authenticating else { return }
        authenticating = true
        PasswordAuth.authenticate("Show your saved passwords", force: true) { [weak self] ok in
            guard let self else { return }
            self.authenticating = false
            self.unlocked = ok
            self.updateLockState()
        }
    }

    private func lock() {
        unlocked = false
        if presentedViewController != nil { dismiss(animated: false) }
        _ = finishExport()
        navigationController?.popToViewController(self, animated: false)
        updateLockState()
    }

    private func updateLockState() {
        if unlocked {
            navigationItem.searchController = searchController
            let add = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.add() })
            add.accessibilityLabel = "Add Password"
            let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: UIMenu(children: [
                UIAction(title: "Import Passwords…", image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in self?.importPasswords() },
                UIAction(title: "Export Passwords…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.exportPasswords() },
            ]))
            more.accessibilityLabel = "More"
            navigationItem.rightBarButtonItems = [add, more]
            PasswordStore.shared.whenLoaded { [weak self] in self?.reload() }
        } else {
            navigationItem.searchController = nil
            navigationItem.rightBarButtonItems = nil
            sections = []
            neverSaved = []
            tableView.reloadData()
        }
        setNeedsUpdateContentUnavailableConfiguration()
    }

    override func updateContentUnavailableConfiguration(using state: UIContentUnavailableConfigurationState) {
        if !unlocked {
            var config = UIContentUnavailableConfiguration.empty()
            config.image = Design.symbol("lock.fill", size: 40, weight: .light)
            config.imageProperties.tintColor = Design.accent
            config.text = "Passwords Are Locked"
            config.textProperties.font = Design.font(.title3, weight: .semibold)
            config.secondaryText = "Unlock with Face ID or your passcode to see your saved passwords."
            var button = UIButton.Configuration.filled()
            button.title = "Unlock"
            button.cornerStyle = .capsule
            button.baseBackgroundColor = Design.accent
            config.button = button
            config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.unlock() }
            contentUnavailableConfiguration = config
        } else if sections.isEmpty && neverSaved.isEmpty {
            if !searchText.isEmpty { contentUnavailableConfiguration = UIContentUnavailableConfiguration.search(); return }
            var config = UIContentUnavailableConfiguration.empty()
            config.image = Design.symbol("key", size: 40, weight: .light)
            config.imageProperties.tintColor = Design.textTertiary
            config.text = "No Saved Passwords"
            config.textProperties.font = Design.font(.title3, weight: .semibold)
            config.secondaryText = "When you sign in to a website, Kite offers to save the password here."
            contentUnavailableConfiguration = config
        } else {
            contentUnavailableConfiguration = nil
        }
    }

    // MARK: Data

    func updateSearchResults(for searchController: UISearchController) {
        searchText = searchController.searchBar.text ?? ""
        reload()
    }

    private func reload() {
        guard unlocked, isViewLoaded else { return }
        let needle = searchText.lowercased().trimmingCharacters(in: .whitespaces)
        let logins = PasswordStore.shared.logins.filter {
            needle.isEmpty || $0.origin.display.contains(needle) || $0.username.lowercased().contains(needle)
        }.sorted { ($0.origin.site, $0.origin.display, $0.username.lowercased()) < ($1.origin.site, $1.origin.display, $1.username.lowercased()) }
        var grouped: [(String, [Login])] = []
        // A few logins: one list. Many: A–Z sections with an index.
        guard logins.count > 12 else {
            sections = logins.isEmpty ? [] : [("", logins)]
            neverSaved = needle.isEmpty ? PasswordStore.shared.neverSaved.sorted() : []
            tableView.reloadData()
            setNeedsUpdateContentUnavailableConfiguration()
            return
        }
        for login in logins {
            let first = login.origin.site.first.map { $0.isLetter ? String($0).uppercased() : "#" } ?? "#"
            if grouped.last?.0 == first { grouped[grouped.count - 1].1.append(login) } else { grouped.append((first, [login])) }
        }
        sections = grouped
        neverSaved = needle.isEmpty ? PasswordStore.shared.neverSaved.sorted() : []
        tableView.reloadData()
        setNeedsUpdateContentUnavailableConfiguration()
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count + (neverSaved.isEmpty ? 0 : 1) }

    private func isNeverSection(_ section: Int) -> Bool { section == sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        isNeverSection(section) ? neverSaved.count : sections[section].logins.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        isNeverSection(section) ? "Never Saved" : (sections[section].letter.isEmpty ? nil : sections[section].letter)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        isNeverSection(section) ? "Kite won’t offer to save passwords on these websites." : nil
    }

    override func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        sections.count > 4 && searchText.isEmpty ? sections.map(\.letter) : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if isNeverSection(indexPath.section) {
            let cell = tableView.dequeueReusableCell(withIdentifier: "plain", for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = SiteOrigin(string: neverSaved[indexPath.row])?.display ?? neverSaved[indexPath.row]
            content.textProperties.color = Design.textSecondary
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            return cell
        }
        let login = sections[indexPath.section].logins[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: LibraryCell.reuseID, for: indexPath) as! LibraryCell
        cell.configure(title: login.origin.display, subtitle: login.username.isEmpty ? "No user name" : login.username,
                       url: URL(string: login.origin.string))
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isNeverSection(indexPath.section) else { return }
        let login = sections[indexPath.section].logins[indexPath.row]
        navigationController?.pushViewController(PasswordDetailViewController(login: login), animated: true)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        if isNeverSection(indexPath.section) {
            let origin = neverSaved[indexPath.row]
            return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .destructive, title: "Remove") { _, _, done in
                PasswordStore.shared.setNeverSave(origin, false)
                done(true)
            }])
        }
        let login = sections[indexPath.section].logins[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            self?.confirmDelete(login) { done($0) }
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard !isNeverSection(indexPath.section) else { return nil }
        let login = sections[indexPath.section].logins[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Copy User Name", image: UIImage(systemName: "person")) { _ in UIPasteboard.general.string = login.username },
                UIAction(title: "Copy Password", image: UIImage(systemName: "key")) { _ in PasswordClipboard.copyPassword(of: login) },
                UIAction(title: "Copy Website", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.string = login.origin.string },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.confirmDelete(login) { _ in } },
            ])
        }
    }

    private func confirmDelete(_ login: Login, done: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: "Delete Password?",
                                      message: "The password for \(login.username.isEmpty ? login.origin.display : login.username) on \(login.origin.display) will be deleted from Kite.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false) })
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in
            PasswordStore.shared.delete(login) { _ in }
            done(true)
        })
        present(alert, animated: true)
    }

    private func add() {
        let editor = PasswordEditViewController(login: nil, password: "")
        let navigation = UINavigationController(rootViewController: editor)
        navigation.view.tintColor = Design.accent
        present(navigation, animated: true)
    }

    // MARK: Import and export (PasswordCSV)

    private func importPasswords() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.commaSeparatedText, .plainText], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func exportPasswords() {
        PasswordAuth.authenticate("Export your saved passwords", force: true) { [weak self] ok in
            guard ok, let self else { return }
            let alert = UIAlertController(title: "Export Passwords?",
                                          message: "The file isn’t encrypted: anyone who can open it can read your passwords. Delete it when you no longer need it.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Export", style: .default) { [weak self] _ in self?.writeExport() })
            present(alert, animated: true)
        }
    }

    private func writeExport() {
        PasswordCSV.export { [weak self] csv, _ in
            guard let self else { return }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(PasswordCSV.exportFolderPrefix + UUID().uuidString, isDirectory: true)
            let file = folder.appendingPathComponent("Kite Passwords.csv")
            guard let csv,
                  (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                  FileManager.default.createFile(atPath: file.path, contents: Data(csv.utf8),
                                                 attributes: [.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete]) else {
                try? FileManager.default.removeItem(at: folder)
                showAlert("Couldn’t Export Passwords", csv == nil ? "Kite couldn’t read every password from the keychain." : nil)
                return
            }
            exportFolder = folder
            let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
            picker.delegate = self
            present(picker, animated: true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !finishExport(), let url = urls.first else { return }
        let read = PasswordCSV.readImport(url)
        try? FileManager.default.removeItem(at: url)   // Kite's own copy of the file: it holds passwords
        let text: String
        switch read {
        case .success(let value): text = value
        case .failure(.tooLarge): showAlert("Can’t Read This File", "This file is too large for a list of passwords."); return
        case .failure: showAlert("Can’t Read This File", "Kite reads CSV files saved as UTF-8."); return
        }
        PasswordCSV.importCSV(text) { [weak self] result in
            switch result {
            case .success(let report): self?.showAlert(report.added > 0 ? "Passwords Imported" : "No New Passwords", Self.describe(report))
            case .failure(.unavailable): self?.showAlert("Saved Passwords Unavailable", "Unlock your device and try again.")
            case .failure(.unrecognized): self?.showAlert("Can’t Import This File",
                                           "Kite reads CSV files with url and password columns, as Chrome, Safari, 1Password, Firefox and Bitwarden export them.")
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { _ = finishExport() }

    /// Deletes the exported file's temporary copy; false when no export was open.
    private func finishExport() -> Bool {
        guard let folder = exportFolder else { return false }
        exportFolder = nil
        try? FileManager.default.removeItem(at: folder)
        return true
    }

    static func describe(_ report: PasswordCSV.Report) -> String {
        func count(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? one : many.replacingOccurrences(of: "#", with: "\(n)") }
        var lines: [String] = []
        if report.added > 0 { lines.append(count(report.added, "Added 1 password.", "Added # passwords.")) }
        if report.skipped > 0 { lines.append(count(report.skipped, "1 was already saved.", "# were already saved.")) }
        if report.conflicts > 0 {
            lines.append(count(report.conflicts, "1 kept as it was: Kite has a different password saved for it.",
                               "# kept as they were: Kite has different passwords saved for them."))
        }
        if report.errors > 0 { lines.append(count(report.errors, "1 row had no password or website.", "# rows had no password or website.")) }
        if report.failed > 0 { lines.append(count(report.failed, "1 couldn’t be saved to the keychain.", "# couldn’t be saved to the keychain.")) }
        return lines.isEmpty ? "The file has no passwords." : lines.joined(separator: "\n")
    }

    private func showAlert(_ title: String, _ message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

/// Copying a password: the clipboard item stays on this device (no Universal Clipboard)
/// and expires after 90 seconds.
@MainActor
enum PasswordClipboard {
    static func copy(_ secret: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: secret]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(90)])
    }

    static func copyPassword(of login: Login) {
        PasswordAuth.authenticate("Copy the password for \(login.origin.display)") { ok in
            guard ok else { return }
            PasswordStore.shared.password(for: login) { if let secret = $0 { copy(secret) } }
        }
    }
}

/// One saved login: user name, password (hidden until tapped), website, dates.
@MainActor
final class PasswordDetailViewController: UITableViewController {
    private var login: Login
    private var password: String?
    private var revealed = false

    init(login: Login) {
        self.login = login
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = login.origin.display
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .edit, primaryAction: UIAction { [weak self] _ in self?.edit() })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.accessibilityIdentifier = "passwordDetail"
        PasswordStore.shared.password(for: login) { [weak self] secret in
            self?.password = secret
            self?.tableView.reloadData()
        }
        let header = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 96))
        let icon = LibraryIconView()
        icon.frame = CGRect(x: 0, y: 20, width: 56, height: 56)
        icon.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]
        icon.center.x = header.bounds.midX
        icon.show(url: URL(string: login.origin.string), title: login.origin.display)
        header.addSubview(icon)
        tableView.tableHeaderView = header
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 3 : 1 }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 1, let modified = login.modified ?? login.created else { return nil }
        return "Last changed " + modified.formatted(date: .abbreviated, time: .shortened)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.valueCell()
        cell.accessoryType = .none
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            content.text = "User Name"
            content.secondaryText = login.username.isEmpty ? "None" : login.username
        case (0, 1):
            content.text = "Password"
            content.secondaryText = revealed ? (password ?? "") : String(repeating: "•", count: 10)
            content.secondaryTextProperties.font = revealed ? .monospacedSystemFont(ofSize: 16, weight: .regular) : Design.font(.body)
            cell.accessibilityHint = revealed ? "Double-tap to hide or copy" : "Double-tap to show"
        case (0, _):
            content.text = "Website"
            content.secondaryText = login.origin.string
        case (1, _):
            content.text = "Copy Password"
            content.textProperties.color = Design.accent
        default:
            content.text = "Delete Password"
            content.textProperties.color = .systemRed
        }
        content.secondaryTextProperties.color = Design.textSecondary
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch (indexPath.section, indexPath.row) {
        case (0, 0): UIPasteboard.general.string = login.username
        case (0, 1):
            if revealed, let password {
                let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
                sheet.addAction(UIAlertAction(title: "Copy Password", style: .default) { _ in PasswordClipboard.copy(password) })
                sheet.addAction(UIAlertAction(title: "Hide Password", style: .default) { [weak self] _ in
                    self?.revealed = false
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                })
                sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
                present(sheet, animated: true)
            } else {
                revealed = true
                tableView.reloadRows(at: [indexPath], with: .none)
            }
        case (0, _): UIPasteboard.general.string = login.origin.string
        case (1, _): if let password { PasswordClipboard.copy(password) }
        default: confirmDelete()
        }
    }

    private func confirmDelete() {
        let alert = UIAlertController(title: "Delete Password?", message: "This password will be deleted from Kite.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            guard let self else { return }
            PasswordStore.shared.delete(self.login) { _ in }
            self.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }

    private func edit() {
        let editor = PasswordEditViewController(login: login, password: password ?? "")
        editor.onSave = { [weak self] login, password in
            self?.login = login
            self?.password = password
            self?.title = login.origin.display
            self?.tableView.reloadData()
        }
        let navigation = UINavigationController(rootViewController: editor)
        navigation.view.tintColor = Design.accent
        present(navigation, animated: true)
    }
}

/// Add or edit a login: website, user name, password (with a strong-password suggestion).
@MainActor
final class PasswordEditViewController: UITableViewController, UITextFieldDelegate {
    private let original: Login?
    private let siteField = UITextField()
    private let userField = UITextField()
    private let passwordField = UITextField()
    var onSave: ((Login, String) -> Void)?

    init(login: Login?, password: String) {
        original = login
        super.init(style: .insetGrouped)
        siteField.text = login?.origin.string
        userField.text = login?.username
        passwordField.text = password
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = original == nil ? "New Password" : "Edit Password"
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        let save = UIBarButtonItem(systemItem: .save, primaryAction: UIAction { [weak self] _ in self?.save() })
        save.style = .done
        navigationItem.rightBarButtonItem = save
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        siteField.placeholder = "example.com"
        siteField.keyboardType = .URL
        siteField.textContentType = .URL
        userField.placeholder = "User Name"
        userField.textContentType = .username
        passwordField.placeholder = "Password"
        passwordField.textContentType = .newPassword
        passwordField.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        for field in [siteField, userField, passwordField] {
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.spellCheckingType = .no
            field.clearButtonMode = .whileEditing
            field.delegate = self
            field.addTarget(self, action: #selector(validateForm), for: .editingChanged)
            if field !== passwordField { field.font = Design.font(.body) }
        }
        validateForm()
    }

    @objc private func validateForm() {
        navigationItem.rightBarButtonItem?.isEnabled = SiteOrigin(string: siteField.text ?? "") != nil && !(passwordField.text ?? "").isEmpty
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    private func save() {
        guard let origin = SiteOrigin(string: siteField.text ?? ""), let password = passwordField.text, !password.isEmpty else { return }
        let login = Login(origin: origin, username: (userField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let onSave = onSave
        PasswordStore.shared.save([(login, password)], replacing: original == login ? nil : original) { ok in
            if ok { onSave?(login, password) }
        }
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 3 : 1 }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.contentView.subviews.filter { $0 is UITextField }.forEach { $0.removeFromSuperview() }
        cell.contentConfiguration = nil
        if indexPath.section == 1 {
            var content = UIListContentConfiguration.cell()
            content.text = "Suggest Strong Password"
            content.textProperties.color = Design.accent
            content.image = UIImage(systemName: "key.horizontal")
            cell.contentConfiguration = content
            return cell
        }
        let field = [siteField, userField, passwordField][indexPath.row]
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
            field.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
            field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        cell.selectionStyle = .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        passwordField.text = PasswordStore.generatePassword()
        validateForm()
    }
}
