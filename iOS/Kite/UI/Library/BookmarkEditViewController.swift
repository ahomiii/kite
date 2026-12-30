import UIKit
import UniformTypeIdentifiers

/// Add / edit a bookmark or folder: title, address (bookmarks), and the folder it goes
/// in (Safari's "Location": the folder tree with a checkmark).
@MainActor
final class BookmarkEditViewController: UITableViewController, UITextFieldDelegate {
    private enum Kind { case newBookmark(URL), bookmark(BookmarkStore.Node), newFolder, folder(BookmarkStore.Node) }
    private let kind: Kind
    private let titleField = UITextField()
    private let urlField = UITextField()
    private var parentFolder: BookmarkStore.Node
    private var folders: [(node: BookmarkStore.Node, depth: Int)] = []
    var onSave: (() -> Void)?

    static func wrap(_ editor: BookmarkEditViewController) -> UINavigationController {
        let navigation = UINavigationController(rootViewController: editor)
        navigation.view.tintColor = Design.accent
        navigation.modalPresentationStyle = .formSheet
        return navigation
    }

    /// A new bookmark of a page (the page menu's "Add Bookmark").
    init(adding url: URL, title: String, in folder: BookmarkStore.Node? = nil) {
        kind = .newBookmark(url)
        parentFolder = folder ?? BookmarkStore.shared.favorites
        super.init(style: .insetGrouped)
        titleField.text = title
        urlField.text = url.absoluteString
    }

    init(editing node: BookmarkStore.Node) {
        kind = node.isFolder ? .folder(node) : .bookmark(node)
        parentFolder = BookmarkStore.shared.location(of: node)?.parent ?? BookmarkStore.shared.root
        super.init(style: .insetGrouped)
        titleField.text = node.title
        urlField.text = node.url?.absoluteString
    }

    init(newFolderIn folder: BookmarkStore.Node) {
        kind = .newFolder
        parentFolder = folder
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var isFolder: Bool {
        switch kind { case .newFolder, .folder: true; default: false }
    }

    private var editedNode: BookmarkStore.Node? {
        switch kind { case .bookmark(let node), .folder(let node): node; default: nil }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        switch kind {
        case .newBookmark: title = "Add Bookmark"
        case .bookmark: title = "Edit Bookmark"
        case .newFolder: title = "New Folder"
        case .folder: title = "Edit Folder"
        }
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        let save = UIBarButtonItem(systemItem: .save, primaryAction: UIAction { [weak self] _ in self?.save() })
        save.style = .done
        navigationItem.rightBarButtonItem = save

        for field in [titleField, urlField] {
            field.font = Design.font(.body)
            field.adjustsFontForContentSizeCategory = true
            field.clearButtonMode = .whileEditing
            field.delegate = self
            field.returnKeyType = .done
            field.addTarget(self, action: #selector(validateForm), for: .editingChanged)
        }
        titleField.placeholder = isFolder ? "Folder Name" : "Title"
        titleField.accessibilityIdentifier = "bookmarkTitle"
        urlField.placeholder = "Address"
        urlField.keyboardType = .URL
        urlField.autocapitalizationType = .none
        urlField.autocorrectionType = .no
        urlField.textContentType = .URL
        urlField.accessibilityIdentifier = "bookmarkURL"

        // A folder can't move into itself or its subfolders.
        folders = BookmarkStore.shared.folders().filter { entry in
            guard let node = editedNode, node.isFolder else { return true }
            return !BookmarkStore.shared.contains(node, entry.node)
        }
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        validateForm()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if case .newFolder = kind { titleField.becomeFirstResponder() }
    }

    @objc private func validateForm() {
        let titleOK = !(titleField.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty || !isFolder
        let urlOK = isFolder || Self.url(from: urlField.text ?? "") != nil
        navigationItem.rightBarButtonItem?.isEnabled = titleOK && urlOK
    }

    static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = trimmed.contains("://") || trimmed.hasPrefix("about:") ? URL(string: trimmed) : AddressInput.directURL(trimmed),
              BookmarkStore.isAllowed(url) else { return nil }
        return url
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    private func save() {
        let store = BookmarkStore.shared
        let title = (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .newBookmark:
            guard let url = Self.url(from: urlField.text ?? "") else { return }
            store.add(url: url, title: title, to: parentFolder)
        case .bookmark(let node):
            store.update(node, title: title, url: Self.url(from: urlField.text ?? ""))
            moveIfNeeded(node)
        case .newFolder:
            store.addFolder(title: title, to: parentFolder)
        case .folder(let node):
            store.update(node, title: title, url: nil)
            moveIfNeeded(node)
        }
        onSave?()
        dismiss(animated: true)
    }

    private func moveIfNeeded(_ node: BookmarkStore.Node) {
        guard let current = BookmarkStore.shared.location(of: node), current.parent !== parentFolder else { return }
        BookmarkStore.shared.move(node, to: parentFolder, index: parentFolder.children?.count ?? 0)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? (isFolder ? 1 : 2) : folders.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? "Location" : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.contentView.subviews.filter { $0 is UITextField }.forEach { $0.removeFromSuperview() }
        cell.contentConfiguration = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default
        if indexPath.section == 0 {
            let field = indexPath.row == 0 ? titleField : urlField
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
        let entry = folders[indexPath.row]
        var content = UIListContentConfiguration.cell()
        content.text = entry.node === BookmarkStore.shared.root ? "Bookmarks" : entry.node.title
        content.image = UIImage(systemName: BookmarkStore.shared.isFavorites(entry.node) ? "star" : (entry.depth == 0 ? "book" : "folder"))
        content.imageProperties.tintColor = Design.accent
        content.directionalLayoutMargins.leading = CGFloat(entry.depth) * 18
        cell.contentConfiguration = content
        cell.accessoryType = entry.node === parentFolder ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        parentFolder = folders[indexPath.row].node
        tableView.reloadSections([1], with: .none)
    }
}

/// Bookmarks HTML import / export (the Netscape format Safari, Chrome, Firefox and Brave
/// read and write) through the system document picker.
@MainActor
enum BookmarkFiles {
    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        weak var presenter: UIViewController?
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            MainActor.assumeIsolated {
                guard let url = urls.first else { return }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else { BookmarkFiles.report("Couldn’t Read the File", nil, on: presenter); return }
                let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                let count = BookmarkStore.shared.importHTML(html)
                BookmarkFiles.report(count == 0 ? "No Bookmarks Found" : "Imported \(count) Bookmark\(count == 1 ? "" : "s")",
                                     count == 0 ? "Choose a bookmarks file exported by Safari, Chrome, Firefox or another browser."
                                                : "They are in the “Imported” folder.", on: presenter)
            }
        }
    }

    private static var delegate: PickerDelegate?

    static func importBookmarks(from presenter: UIViewController) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.html, .data])
        let delegate = PickerDelegate()
        delegate.presenter = presenter
        self.delegate = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    static func exportBookmarks(from presenter: UIViewController) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Kite Bookmarks.html")
        do {
            try Data(BookmarkStore.shared.exportHTML().utf8).write(to: url, options: .atomic)
        } catch {
            report("Couldn’t Export Bookmarks", error.localizedDescription, on: presenter)
            return
        }
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        presenter.present(picker, animated: true)
    }

    fileprivate static func report(_ title: String, _ message: String?, on presenter: UIViewController?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter?.present(alert, animated: true)
    }
}

/// The page menu's save group (after Share… where the chrome has it): Add Bookmark,
/// Add to Favorites, Add to Reading List.
@MainActor
enum LibraryPageMenu {
    static func register() {
        PageMenu.register(order: 210) { tab, browser in
            guard let url = tab.url, !tab.isBlank, url.scheme == "http" || url.scheme == "https" else { return [] }
            let title = tab.title
            let store = BookmarkStore.shared
            var items: [UIMenuElement] = []
            if let node = store.node(for: url) {
                items.append(UIAction(title: "Edit Bookmark", image: UIImage(systemName: "book.fill")) { _ in
                    browser.presentOnTop(BookmarkEditViewController.wrap(BookmarkEditViewController(editing: node)))
                })
            } else {
                items.append(UIAction(title: "Add Bookmark", image: UIImage(systemName: "book")) { _ in
                    browser.presentOnTop(BookmarkEditViewController.wrap(BookmarkEditViewController(adding: url, title: title, in: store.root)))
                })
            }
            if store.isFavorite(url) {
                items.append(UIAction(title: "Remove from Favorites", image: UIImage(systemName: "star.slash")) { _ in
                    for node in store.favorites.children ?? [] where node.url.map(BookmarkStore.key) == BookmarkStore.key(url) { store.remove(node) }
                })
            } else {
                items.append(UIAction(title: "Add to Favorites", image: UIImage(systemName: "star")) { _ in
                    store.add(url: url, title: title, to: store.favorites)
                })
            }
            if !ReadingList.shared.contains(url) {
                items.append(UIAction(title: "Add to Reading List", image: UIImage(systemName: "eyeglasses")) { _ in
                    ReadingList.shared.add(url: url, title: title)
                })
            }
            return items
        }
    }
}
