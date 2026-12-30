import AppKit
import UniformTypeIdentifiers
import WebKit

/// Chrome/Brave download bubble: "Recent downloads" with up to 6 items (file
/// icon, name, status with speed and time left, progress bar), open on click,
/// Pause/Resume, Cancel and Show in Finder buttons, and "Full download
/// history" → Settings ▸ Downloads. Live while open only, through the shared
/// ≤ 2 Hz `DownloadProgressMonitor` (rows update in place).
@MainActor
final class DownloadsBubble {
    static let shared = DownloadsBubble()

    private lazy var window = BubbleWindow(radius: 12)
    private weak var controller: BrowserWindowController?
    private let width: CGFloat = 320
    private let root = SurfaceView(fill: nil)
    private var listener: UUID?
    private var iconCache: [String: NSImage] = [:]
    /// Live parts of each row, keyed by item.
    private var rows: [ObjectIdentifier: RowParts] = [:]
    /// Item states the rows were built for (rebuild when one changes).
    private var builtStates: [String] = []
    /// Web view used to resume when the window has no live page.
    private var resumeHost: WKWebView?

    private struct RowParts {
        let status: PassiveLabel
        let bar: DownloadProgressBar
    }

    var isShown: Bool { window.isShown }

    func show(controller: BrowserWindowController, anchor: NSView) {
        if window.isShown { window.dismiss(); return }
        self.controller = controller
        build()
        listener = DownloadProgressMonitor.shared.addListener { [weak self] in self?.refresh() }
        window.onClose = { [weak self] in
            guard let self else { return }
            if let listener = self.listener { DownloadProgressMonitor.shared.removeListener(listener) }
            self.listener = nil
            self.rows.removeAll()
            self.iconCache.removeAll()
        }
        window.show(root, below: anchor, alignment: .trailing,
                    appearance: controller.model.isPrivate ? NSAppearance(named: .darkAqua) : nil)
    }

    func dismiss() { window.dismiss() }

    private static func state(_ item: DownloadManager.Item) -> String {
        "\(ObjectIdentifier(item).hashValue)-\(item.finished)-\(item.failed)-\(item.isPaused)-\(item.resumeData != nil)-\(item.filename)"
    }

    /// Monitor tick: rebuild when the set or state of items changed, else
    /// only update bars and status lines.
    /// This window's downloads: a private window never lists normal ones, nor the reverse.
    private var visibleItems: [DownloadManager.Item] {
        guard let model = controller?.model else { return [] }
        return Array(DownloadManager.shared.items(visibleIn: model).prefix(6))
    }

    private func refresh() {
        guard window.isShown else { return }
        let items = visibleItems
        if items.map(Self.state) != builtStates { build(); return }
        for item in items {
            guard let parts = rows[ObjectIdentifier(item)] else { continue }
            parts.status.stringValue = DownloadText.status(item)
            parts.bar.display(item)
        }
    }

    private func build() {
        root.subviews.forEach { $0.removeFromSuperview() }
        rows.removeAll()
        let w = width
        root.place(makeLabel("Recent downloads", size: 15, weight: .semibold), x: 16, midY: 26)
        let close = IconButton(icon: .close, size: 28, iconSize: 18, label: "Close")
        close.onClick = { [weak self] in self?.window.dismiss() }
        root.place(close, x: w - 42, midY: 26, size: NSSize(width: 28, height: 28))
        var y: CGFloat = 48
        let items = visibleItems
        builtStates = items.map(Self.state)
        if items.isEmpty {
            root.place(makeLabel("No downloads", size: 13, color: BraveTheme.textSecondary), x: 16, midY: y + 20)
            y += 40
        }
        for item in items {
            y = addRow(item, y: y)
        }
        y += 4
        let divider = SurfaceView(fill: PanelColors.divider)
        divider.frame = NSRect(x: 0, y: y, width: w, height: 1)
        root.addSubview(divider)
        y += 1
        let footer = HoverRow()
        footer.frame = NSRect(x: 0, y: y, width: w, height: 44)
        footer.place(makeLabel("Full download history", size: 13, weight: .medium), x: 16, midY: 22)
        footer.place(makeIcon(.launch, size: 16), x: w - 38, midY: 22, size: NSSize(width: 20, height: 20))
        footer.action = { [weak self] in
            self?.window.dismiss()
            self?.controller?.openInternal("downloads")
        }
        footer.setAccessibilityRole(.button)
        footer.setAccessibilityLabel("Full download history")
        root.addSubview(footer)
        y += 44
        root.frame = NSRect(x: 0, y: 0, width: w, height: y)
        if window.isShown { window.setContentHeight(y) }
    }

    private func addRow(_ item: DownloadManager.Item, y: CGFloat) -> CGFloat {
        let w = width
        let h: CGFloat = 56
        let row = HoverRow()
        row.frame = NSRect(x: 0, y: y, width: w, height: h)
        let inProgress = !item.finished && !item.failed
        let resumable = item.failed && item.resumeData != nil && canResume(item)
        row.action = { [weak self] in
            guard item.finished, let file = item.destination else { return }
            NSWorkspace.shared.open(file)
            self?.window.dismiss()
        }
        row.setAccessibilityRole(.button)
        row.setAccessibilityLabel(item.filename)

        let icon = PassiveImageView()
        icon.image = fileIcon(for: item)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.alphaValue = item.isPaused || item.failed ? 0.5 : 1
        row.place(icon, x: 24, midY: h / 2, size: NSSize(width: 20, height: 20))
        let name = makeLabel(item.filename.isEmpty ? "Starting…" : item.filename, size: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        let buttons = (inProgress && item.isPausable) || resumable ? 2 : 1
        let textW = w - 60 - 16 - CGFloat(buttons) * 30
        row.place(name, x: 60, midY: inProgress ? 17 : 20, size: NSSize(width: textW, height: 17))
        let status = makeLabel(DownloadText.status(item), size: 12,
                               color: item.failed ? PanelColors.warning : BraveTheme.textSecondary)
        status.toolTip = item.failureMessage
        row.place(status, x: 60, midY: inProgress ? 35 : 37, size: NSSize(width: textW, height: 16))

        var buttonX = w - 44
        if inProgress {
            let bar = DownloadProgressBar()
            bar.frame = NSRect(x: 60, y: 44, width: textW, height: 8)
            row.addSubview(bar)
            bar.display(item)
            rows[ObjectIdentifier(item)] = RowParts(status: status, bar: bar)
            let cancel = IconButton(icon: .close, size: 28, iconSize: 18, label: "Cancel")
            cancel.onClick = { DownloadManager.shared.cancel(item) }
            row.place(cancel, x: buttonX, midY: h / 2, size: NSSize(width: 28, height: 28))
            buttonX -= 30
            let toggle = IconButton(icon: item.isPaused ? .play : .pause, size: 28, iconSize: 18,
                                    label: item.isPaused ? "Resume" : "Pause")
            toggle.isEnabled = !item.isPaused || canResume(item)
            toggle.onClick = { [weak self] in
                if item.isPaused { self?.resume(item) } else { DownloadManager.shared.pause(item) }
            }
            if item.isPausable { row.place(toggle, x: buttonX, midY: h / 2, size: NSSize(width: 28, height: 28)) }
        } else if resumable {
            let retry = IconButton(icon: .retry, size: 28, iconSize: 18, label: "Resume")
            retry.onClick = { [weak self] in self?.resume(item) }
            row.place(retry, x: buttonX, midY: h / 2, size: NSSize(width: 28, height: 28))
        } else if item.finished {
            let reveal = IconButton(icon: .folder, size: 28, iconSize: 18, label: "Show in Finder")
            reveal.onClick = { [weak self] in
                DownloadManager.shared.reveal(item)
                self?.window.dismiss()
            }
            row.place(reveal, x: buttonX, midY: h / 2, size: NSSize(width: 28, height: 28))
        }
        root.addSubview(row)
        return y + h
    }

    /// Resumes in a web view on the download's own data store: a live tab of this
    /// window using it, else a throwaway web view on that store. Never in another store.
    func resume(_ item: DownloadManager.Item) {
        guard let controller, item.isVisible(in: controller.model), let webView = resumeWebView(for: item) else { return }
        DownloadManager.shared.resume(item, using: webView)
    }

    private func canResume(_ item: DownloadManager.Item) -> Bool {
        guard let controller, item.isVisible(in: controller.model) else { return false }
        return item.dataStore != nil || !item.isPrivate
    }

    private func resumeWebView(for item: DownloadManager.Item) -> WKWebView? {
        guard let controller else { return nil }
        let model = controller.model
        let candidates = [model.selectedTab?.webView].compactMap { $0 } + model.allTabs.compactMap(\.webView)
        if let webView = candidates.first(where: { DownloadManager.shared.canResume(item, using: $0) }) { return webView }
        // No page on that store open (New Tab Page): a throwaway web view of it.
        let configuration = WebEngine.shared.makeConfiguration(isPrivate: model.isPrivate, group: model.privateGroup)
        if let store = item.dataStore { configuration.websiteDataStore = store }
        let host = KiteWebView(frame: .zero, configuration: configuration)
        guard DownloadManager.shared.canResume(item, using: host) else { return nil }
        resumeHost = host
        return host
    }

    private func fileIcon(for item: DownloadManager.Item) -> NSImage {
        let ext = (item.filename as NSString).pathExtension.lowercased()
        let key = ext + (item.finished ? "+" : "")
        if let cached = iconCache[key] { return cached }
        let image: NSImage
        if item.finished, let path = item.destination?.path, FileManager.default.fileExists(atPath: path) {
            image = NSWorkspace.shared.icon(forFile: path)
        } else {
            image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        iconCache[key] = image
        return image
    }
}
