import UIKit
import WebKit
import QuickLook
import UniformTypeIdentifiers

/// Downloads, Safari's way: files go to the app's Documents/Downloads (Files ▸ On My
/// iPhone ▸ Kite ▸ Downloads, `UIFileSharingEnabled`), a toast in the window says so,
/// and the Downloads list shows progress with cancel / retry, then open (Quick Look),
/// share, show in Files. Finished downloads of normal tabs are remembered across
/// launches; private tabs' downloads are kept on disk (like Safari) but listed only until
/// private browsing ends.
///
/// In the background: while a download runs the app holds a background task, so a trip to
/// another app doesn't stop it. If iOS ends that time first, each download is stopped with
/// its resume data and waits in the list as Paused, with Resume.
@MainActor
final class Downloads: NSObject {
    static let shared = Downloads()

    final class Item {
        enum State: Equatable { case downloading, finished, failed(String), cancelled, paused }
        let id = UUID()
        var filename: String
        var source: URL?
        var fileURL: URL?
        // The Files app must only see finished downloads. Interrupted bytes
        // live in the app's temporary directory, never under the final name.
        fileprivate var partial: URL?
        deinit { if let partial { try? FileManager.default.removeItem(at: partial) } }
        var state: State = .downloading
        var received: Int64 = 0
        var total: Int64 = 0
        var date = Date()
        let isPrivate: Bool
        fileprivate var download: WKDownload?
        fileprivate var resumeData: Data?
        fileprivate weak var tab: Tab?
        fileprivate var observation: NSKeyValueObservation?
        fileprivate var lastNotified = Date.distantPast

        init(filename: String, source: URL?, isPrivate: Bool) {
            self.filename = filename
            self.source = source
            self.isPrivate = isPrivate
        }

        var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
        var isActive: Bool { state == .downloading }
    }

    private(set) var items: [Item] = []
    private var observers: [UUID: (Item?) -> Void] = [:]
    private let saveQueue = DispatchQueue(label: "kite.downloads.save", qos: .utility)
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// A web view to resume downloads in when no tab of their kind has one.
    private var helperWebView: WKWebView?

    /// Documents/Downloads (made on first use).
    static var folder: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var listFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads.plist")
    }

    static func install() {
        WebHooks.shared.download = { download, tab in Downloads.shared.track(download, tab: tab) }
        Panels.showDownloads = { browser in
            let list = DownloadsViewController()
            let navigation = UINavigationController(rootViewController: list)
            navigation.modalPresentationStyle = .pageSheet
            if let sheet = navigation.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
            }
            browser.presentOnTop(navigation)
        }
        PageMenu.register(order: 300) { _, browser in
            guard !Downloads.shared.loadedItems.isEmpty else { return [] }
            let active = Downloads.shared.items.filter(\.isActive).count
            let action = UIAction(title: "Downloads", subtitle: active > 0 ? "\(active) in progress" : nil,
                                  image: UIImage(systemName: "arrow.down.circle")) { [weak browser] _ in
                if let browser { Panels.showDownloads(browser) }
            }
            action.accessibilityIdentifier = "menu.downloads"
            return [action]
        }
    }

    // MARK: Observers

    @discardableResult
    func observe(_ body: @escaping (Item?) -> Void) -> UUID {
        let token = UUID()
        observers[token] = body
        return token
    }

    func removeObserver(_ token: UUID?) { if let token { observers[token] = nil } }

    /// `item` nil: the list itself changed.
    private func notify(_ item: Item?) {
        for observer in observers.values { observer(item) }
        updateBackgroundTask()
    }

    // MARK: Background

    var holdsBackgroundTask: Bool { backgroundTask != .invalid }

    /// Holds a background task exactly while a download runs.
    private func updateBackgroundTask() {
        let active = items.contains(where: \.isActive)
        if active, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Kite downloads") {
                MainActor.assumeIsolated { Downloads.shared.backgroundTimeEnded() }
            }
        } else if !active, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        if !active { helperWebView = nil }
    }

    /// iOS is about to suspend the app: every running download stops with its resume data
    /// (Paused), then the task ends.
    func backgroundTimeEnded() {
        for item in items where item.isActive {
            let download = item.download
            item.state = .paused
            item.observation = nil
            item.download = nil
            download?.cancel { data in
                MainActor.assumeIsolated {
                    if item.state == .paused && item.download == nil { item.resumeData = data }
                }
            }
        }
        // The expiration handler cannot wait for WebKit callbacks.
        notify(nil)
    }

    // MARK: List

    private var loaded = false

    /// The list, with the saved one read on first use (not at launch).
    var loadedItems: [Item] {
        loadIfNeeded()
        return items
    }

    private struct Record: Codable {
        var filename: String
        var source: URL?
        var file: String
        var size: Int64
        var date: Date
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: Self.listFile),
              let records = try? PropertyListDecoder().decode([Record].self, from: data) else { return }
        let restored = records.compactMap { record -> Item? in
            guard record.file != ".", record.file != "..", !record.file.isEmpty, !record.file.contains("/") else { return nil }
            let url = Self.folder.appendingPathComponent(record.file)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let item = Item(filename: record.filename, source: record.source, isPrivate: false)
            item.fileURL = url
            item.state = .finished
            item.received = record.size
            item.total = record.size
            item.date = record.date
            return item
        }
        items = restored + items
    }

    private func save() {
        let records = items.filter { !$0.isPrivate && $0.state == .finished }.compactMap { item -> Record? in
            guard let file = item.fileURL else { return nil }
            return Record(filename: item.filename, source: item.source, file: file.lastPathComponent, size: item.total, date: item.date)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(records) else { return }
        let url = Self.listFile
        saveQueue.async { try? data.write(to: url, options: .atomic) }
    }

    func remove(_ item: Item, deleteFile: Bool) {
        if item.isActive { item.download?.cancel(nil) }
        if deleteFile, item.state == .finished, let file = item.fileURL { try? FileManager.default.removeItem(at: file) }
        items.removeAll { $0 === item }
        save()
        notify(nil)
    }

    /// Clears finished / failed entries from the list (files stay in Downloads), those started
    /// since `date` (Clear History's time range).
    func clearInactive(since date: Date = .distantPast) {
        loadIfNeeded()
        items.removeAll { !$0.isActive && $0.date >= date }
        save()
        notify(nil)
    }

    func forgetPrivate() {
        let before = items.count
        items.removeAll { $0.isPrivate && !$0.isActive }
        if items.count != before { notify(nil) }
    }

    // MARK: Downloading

    func track(_ download: WKDownload, tab: Tab?) {
        loadIfNeeded()
        let item = Item(filename: download.originalRequest?.url?.lastPathComponent ?? "Download",
                        source: download.originalRequest?.url, isPrivate: tab?.isPrivate ?? false)
        item.tab = tab
        items.append(item)
        attach(download, to: item)
    }

    private func attach(_ download: WKDownload, to item: Item) {
        item.download = download
        item.state = .downloading
        download.delegate = self
        let id = item.id
        item.observation = download.progress.observe(\.completedUnitCount) { progress, _ in
            let completed = progress.completedUnitCount, total = progress.totalUnitCount
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let downloads = Downloads.shared
                    guard let item = downloads.items.first(where: { $0.id == id }), item.isActive else { return }
                    item.received = completed
                    item.total = max(total, 0)
                    // At most ~6 list updates a second per download.
                    if Date().timeIntervalSince(item.lastNotified) > 0.16 {
                        item.lastNotified = Date()
                        downloads.notify(item)
                    }
                }
            }
        }
        notify(nil)
    }

    /// Starts downloading `url` (context menu "Download Linked File").
    func start(_ url: URL, in tab: Tab) {
        guard let webView = tab.webView else { return }
        webView.startDownload(using: URLRequest(url: url)) { download in
            MainActor.assumeIsolated { Downloads.shared.track(download, tab: tab) }
        }
    }

    func cancel(_ item: Item) {
        guard item.isActive, let download = item.download else { return }
        download.cancel { data in
            MainActor.assumeIsolated {
                guard item.download === download else { return }
                item.resumeData = data
                item.state = .cancelled
                item.download = nil
                Downloads.shared.notify(item)
            }
        }
    }

    /// Retries a failed, cancelled or paused download (resumed where it stopped when possible).
    func retry(_ item: Item) {
        guard !item.isActive, let webView = webView(for: item) else { return }
        // Resume data continues the same row (and file); otherwise a fresh download.
        if let data = item.resumeData {
            item.resumeData = nil
            item.state = .downloading
            notify(item)
            webView.resumeDownload(fromResumeData: data) { download in
                guard item.isActive, Downloads.shared.items.contains(where: { $0 === item }) else {
                    download.cancel(nil)
                    return
                }
                Downloads.shared.attach(download, to: item)
            }
            return
        }
        guard let source = item.source else { return }
        item.state = .downloading
        notify(item)
        webView.startDownload(using: URLRequest(url: source)) { download in
            guard item.isActive, Downloads.shared.items.contains(where: { $0 === item }) else {
                download.cancel(nil)
                return
            }
            Downloads.shared.attach(download, to: item)
        }
    }

    private func item(for download: WKDownload) -> Item? { items.first { $0.download === download } }

    /// The item's tab's web view, another tab's of the same kind, else (normal downloads)
    /// a web view kept only while downloads run. A private download needs a private tab.
    private func webView(for item: Item) -> WKWebView? {
        if let webView = item.tab?.webView { return webView }
        for store in TabLifecycle.shared.allStores {
            if let webView = store.allTabs.first(where: { $0.isPrivate == item.isPrivate && $0.hasWebView })?.webView { return webView }
        }
        guard !item.isPrivate else { return nil }
        if let helperWebView { return helperWebView }
        let webView = WKWebView(frame: .zero, configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
        helperWebView = webView
        return webView
    }

    /// Saves data Kite made (Save as PDF) into Downloads and lists it.
    func saveFile(_ data: Data, name: String, source: URL?, isPrivate: Bool) -> URL? {
        loadIfNeeded()
        let url = Self.uniqueURL(for: name)
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        let item = Item(filename: url.lastPathComponent, source: source, isPrivate: isPrivate)
        item.fileURL = url
        item.state = .finished
        item.total = Int64(data.count)
        item.received = item.total
        items.append(item)
        save()
        notify(nil)
        return url
    }

    /// Debug scenarios: an empty list, the listed files gone too, and earlier copies of the
    /// files the scenario saves again (`prefixes`), so their names stay as given.
    func removeAllForTesting(filesStartingWith prefixes: [String] = []) {
        loadIfNeeded()
        for item in items where !item.isActive { remove(item, deleteFile: true) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        for name in names where prefixes.contains(where: { name.hasPrefix($0) }) {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name))
        }
    }

    func appendForTesting(_ item: Item) {
        loadIfNeeded()
        items.append(item)
        notify(nil)
    }

    // MARK: Files

    /// A file name that is safe on disk: no path separators or control characters, not
    /// hidden, at most 120 characters, with the extension kept.
    static func safeFilename(_ name: String, extension ext: String? = nil) -> String {
        var base = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)).joined(separator: "-")
        base = base.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if base.isEmpty { base = "Download" }
        var suffix = ""
        if let ext {
            suffix = "." + ext
            if base.lowercased().hasSuffix(suffix.lowercased()) { base = String(base.dropLast(suffix.count)) }
        } else if let dot = base.lastIndex(of: "."), base.distance(from: dot, to: base.endIndex) <= 10 {
            suffix = String(base[dot...])
            base = String(base[..<dot])
        }
        if base.count > 120 { base = String(base.prefix(120)) }
        return base + suffix
    }

    /// `name` in the Downloads folder, numbered ("file 2.zip") when taken.
    static func uniqueURL(for name: String) -> URL {
        let folder = Self.folder
        let safe = safeFilename(name)
        var url = folder.appendingPathComponent(safe)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)")
            counter += 1
        }
        return url
    }

    static func symbol(for filename: String) -> String {
        guard let type = UTType(filenameExtension: (filename as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) { return "doc.text" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        return "doc"
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    fileprivate func announce(_ item: Item, finished: Bool) {
        let browser = item.tab?.browser ?? BrowserViewController.all.first
        if finished {
            Toast.show("Downloaded “\(item.filename)”", symbol: "checkmark.circle", in: browser, actionTitle: "Show") { [weak browser] in
                if let browser { Panels.showDownloads(browser) }
            }
        } else {
            Toast.show("Downloading “\(item.filename)”", symbol: "arrow.down.circle", in: browser, actionTitle: "Show") { [weak browser] in
                if let browser { Panels.showDownloads(browser) }
            }
        }
    }
}

extension Downloads: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let url = Self.uniqueURL(for: suggestedFilename.isEmpty ? (response.url?.lastPathComponent ?? "Download") : suggestedFilename)
        guard let item = item(for: download) else { return nil }
        item.filename = url.lastPathComponent
        if let previous = item.partial { try? FileManager.default.removeItem(at: previous) }
        item.partial = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".download")
        item.total = max(response.expectedContentLength, 0)
        notify(item)
        announce(item, finished: false)
        return item.partial
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        item.download = nil
        item.observation = nil
        do {
            guard let partial = item.partial else { throw CocoaError(.fileNoSuchFile) }
            let destination = Self.uniqueURL(for: item.filename)
            try FileManager.default.moveItem(at: partial, to: destination)
            item.partial = nil
            item.fileURL = destination
            item.filename = destination.lastPathComponent
            item.state = .finished
        } catch {
            item.state = .failed(error.localizedDescription)
            notify(item)
            return
        }
        if let file = item.fileURL, let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            item.total = Int64(size)
            item.received = item.total
        }
        save()
        notify(item)
        announce(item, finished: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download) else { return }
        item.resumeData = resumeData
        item.download = nil
        item.observation = nil
        let nsError = error as NSError
        if item.state != .paused {
            item.state = nsError.code == NSURLErrorCancelled ? .cancelled : .failed(nsError.localizedDescription)
            if nsError.code != NSURLErrorCancelled { HealthMonitor.shared.recordDownloadFailure(errorCode: nsError.code) }
        }
        notify(item)
    }
}

// MARK: - List

/// The Downloads sheet: newest first, progress while downloading, then tap to open.
@MainActor
final class DownloadsViewController: UITableViewController, QLPreviewControllerDataSource {
    private var token: UUID?
    private var rows: [Downloads.Item] = []
    private var previewURL: URL?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Downloads"
        tableView.register(DownloadCell.self, forCellReuseIdentifier: "download")
        tableView.accessibilityIdentifier = "downloadsList"
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Clear", primaryAction: UIAction { [weak self] _ in
            Downloads.shared.clearInactive()
            self?.reload()
        })
        token = Downloads.shared.observe { [weak self] item in
            guard let self else { return }
            if let item, let index = rows.firstIndex(where: { $0 === item }),
               let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? DownloadCell {
                cell.show(item)
            } else {
                reload()
            }
        }
        reload()
    }

    deinit { MainActor.assumeIsolated { Downloads.shared.removeObserver(token) } }

    private func reload() {
        rows = Downloads.shared.loadedItems.reversed()
        tableView.reloadData()
        navigationItem.leftBarButtonItem?.isEnabled = rows.contains { !$0.isActive }
        if rows.isEmpty {
            let label = UILabel()
            label.text = "No Downloads"
            label.font = Design.font(.title3, weight: .semibold)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = Design.textSecondary
            label.textAlignment = .center
            tableView.backgroundView = label
        } else {
            tableView.backgroundView = nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "download", for: indexPath) as! DownloadCell
        let item = rows[indexPath.row]
        cell.show(item)
        cell.onAccessory = { [weak self] in self?.accessoryTapped(item) }
        return cell
    }

    private func accessoryTapped(_ item: Downloads.Item) {
        switch item.state {
        case .downloading: Downloads.shared.cancel(item)
        case .failed, .cancelled, .paused: Downloads.shared.retry(item)
        case .finished: reveal(item)
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = rows[indexPath.row]
        if item.state == .finished { open(item) }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let item = rows[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: "Delete") { _, _, done in
            Downloads.shared.remove(item, deleteFile: true)
            done(true)
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let item = rows[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions: [UIMenuElement] = []
            if item.state == .finished {
                actions.append(UIAction(title: "Open", image: UIImage(systemName: "eye")) { _ in self?.open(item) })
                actions.append(UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    self?.share(item, at: indexPath)
                })
                actions.append(UIAction(title: "Show in Files", image: UIImage(systemName: "folder")) { _ in self?.reveal(item) })
            } else if item.isActive {
                actions.append(UIAction(title: "Cancel Download", image: UIImage(systemName: "xmark.circle")) { _ in Downloads.shared.cancel(item) })
            } else if item.state == .paused {
                actions.append(UIAction(title: "Resume", image: UIImage(systemName: "arrow.down.circle")) { _ in Downloads.shared.retry(item) })
            } else {
                actions.append(UIAction(title: "Retry", image: UIImage(systemName: "arrow.clockwise")) { _ in Downloads.shared.retry(item) })
            }
            if let source = item.source, source.scheme == "http" || source.scheme == "https" {
                actions.append(UIAction(title: "Copy Address", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = source })
            }
            actions.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Remove from List", image: UIImage(systemName: "list.bullet")) { _ in Downloads.shared.remove(item, deleteFile: false) },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in Downloads.shared.remove(item, deleteFile: true) },
            ]))
            return UIMenu(children: actions)
        }
    }

    private func open(_ item: Downloads.Item) {
        guard let url = item.fileURL else { return }
        previewURL = url
        let preview = QLPreviewController()
        preview.dataSource = self
        present(preview, animated: true)
    }

    private func share(_ item: Downloads.Item, at indexPath: IndexPath) {
        guard let url = item.fileURL else { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = tableView.cellForRow(at: indexPath) ?? tableView
            popover.sourceRect = popover.sourceView?.bounds ?? .zero
        }
        present(controller, animated: true)
    }

    /// Opens the Files app at the file.
    private func reveal(_ item: Downloads.Item) {
        guard let file = item.fileURL,
              var components = URLComponents(url: file, resolvingAgainstBaseURL: false) else { return }
        components.scheme = "shareddocuments"
        if let url = components.url { UIApplication.shared.open(url) }
    }

    nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        MainActor.assumeIsolated { (previewURL ?? URL(fileURLWithPath: "/")) as NSURL }
    }
}

/// A row of the Downloads list: file icon, name, status / progress, action button.
final class DownloadCell: UITableViewCell {
    private let icon = UIImageView()
    private let name = UILabel()
    private let status = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let button = UIButton(type: .system)
    var onAccessory: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        icon.tintColor = Design.accent
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        name.font = Design.font(.body, weight: .medium)
        name.adjustsFontForContentSizeCategory = true
        name.lineBreakMode = .byTruncatingMiddle
        status.font = Design.font(.footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = Design.textSecondary
        progress.progressTintColor = Design.accent
        button.addAction(UIAction { [weak self] _ in self?.onAccessory?() }, for: .touchUpInside)
        let text = UIStackView(arrangedSubviews: [name, progress, status])
        text.axis = .vertical
        text.spacing = 4
        let row = UIStackView(arrangedSubviews: [icon, text, button])
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 32),
            button.widthAnchor.constraint(equalToConstant: 36),
            button.heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            row.topAnchor.constraint(equalTo: margins.topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: margins.bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: Downloads.Item) {
        icon.image = UIImage(systemName: Downloads.symbol(for: item.filename))
        name.text = item.filename
        let host = item.source?.host.map { " · \($0)" } ?? ""
        progress.isHidden = !item.isActive && item.state != .paused
        progress.progress = Float(item.fraction)
        let symbol: String
        switch item.state {
        case .downloading:
            status.text = item.total > 0 ? "\(Downloads.sizeText(item.received)) of \(Downloads.sizeText(item.total))"
                                         : (item.received > 0 ? Downloads.sizeText(item.received) : "Starting…")
            symbol = "xmark.circle.fill"
            button.accessibilityLabel = "Cancel download"
        case .finished:
            status.text = Downloads.sizeText(item.total) + host
            symbol = "magnifyingglass.circle.fill"
            button.accessibilityLabel = "Show in Files"
        case .failed(let reason):
            status.text = "Failed: \(reason)"
            symbol = "arrow.clockwise.circle.fill"
            button.accessibilityLabel = "Retry download"
        case .cancelled:
            status.text = "Cancelled"
            symbol = "arrow.clockwise.circle.fill"
            button.accessibilityLabel = "Retry download"
        case .paused:
            status.text = item.total > 0 ? "Paused, \(Downloads.sizeText(item.received)) of \(Downloads.sizeText(item.total))" : "Paused"
            symbol = "arrow.down.circle.fill"
            button.accessibilityLabel = "Resume download"
        }
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22)), for: .normal)
        button.tintColor = item.state == .finished ? Design.textSecondary : Design.accent
        accessibilityIdentifier = "download.\(item.filename)"
    }
}
