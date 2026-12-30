import AppKit

/// Download progress for the Brave chrome: one KVO pipeline over the active
/// downloads, coalesced to at most 2 updates a second, that samples speed,
/// drives the toolbar ring, the downloads bubble and Chrome's Dock-tile
/// progress bar. Nothing runs while no download is transferring.
@MainActor
final class DownloadProgressMonitor {
    static let shared = DownloadProgressMonitor()

    /// Called on each (throttled) tick and after every DownloadManager change.
    private var listeners: [UUID: () -> Void] = [:]
    private var observations: [NSKeyValueObservation] = []
    private var pending = false
    private var registered = false
    private let dock = DockProgress()
    static let interval: TimeInterval = 0.5

    @discardableResult
    func addListener(_ listener: @escaping () -> Void) -> UUID {
        start()
        let id = UUID()
        listeners[id] = listener
        return id
    }

    func removeListener(_ id: UUID) { listeners[id] = nil }

    private func start() {
        guard !registered else { return }
        registered = true
        DownloadManager.shared.onChange.append { [weak self] in self?.downloadsChanged() }
        downloadsChanged()
    }

    var transferring: [DownloadManager.Item] {
        DownloadManager.shared.items.filter { !$0.finished && !$0.failed && !$0.isPaused }
    }

    /// Trigger a throttled refresh when a custom transfer (e.g. video download/conversion) updates.
    func noteProgress() {
        start()
        schedule()
    }

    private func downloadsChanged() {
        // Re-observe only the downloads that are moving (paused ones are quiet).
        observations = transferring.flatMap { item in
            [
                item.progress.observe(\.completedUnitCount, options: []) { [weak self] _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.schedule() } }
                },
                item.progress.observe(\.totalUnitCount, options: []) { [weak self] _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.schedule() } }
                },
            ]
        }
        tick()
    }

    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.interval) { [weak self] in
            self?.pending = false
            self?.tick()
        }
    }

    /// What the Dock progress counts: active, non-private downloads.
    static func dockItems(_ items: [DownloadManager.Item]) -> [DownloadManager.Item] {
        items.filter { !$0.finished && !$0.failed && !$0.isPrivate }
    }

    private func tick() {
        for item in DownloadManager.shared.items where !item.finished && !item.failed { item.sample() }
        // The Dock tile is visible from everywhere: private downloads never show there.
        dock.update(Self.dockItems(DownloadManager.shared.items))
        for listener in listeners.values { listener() }
    }
}

/// Chrome's Dock icon download progress: the app icon with a progress bar
/// along the bottom (and the count when several files download). The tile is
/// only redrawn on monitor ticks (≤ 2 Hz) and handed back to AppKit when done.
@MainActor
private final class DockProgress {
    private var view: DockProgressView?

    func update(_ active: [DownloadManager.Item]) {
        let tile = NSApp.dockTile
        guard !active.isEmpty else {
            if view != nil {
                view = nil
                tile.contentView = nil
                tile.badgeLabel = nil
                tile.display()
            }
            return
        }
        let fraction: Double = {
            if active.count == 1, let single = active[0].displayFraction { return single }
            let total = active.reduce(Int64(0)) { $0 + $1.totalBytes }
            let done = active.reduce(Int64(0)) { $0 + $1.completedBytes }
            if total > 0 { return min(1, max(0, Double(done) / Double(total))) }
            let known = active.compactMap(\.displayFraction)
            return known.isEmpty ? 0 : known.reduce(0, +) / Double(known.count)
        }()
        if view == nil {
            let created = DockProgressView(frame: NSRect(origin: .zero, size: tile.size))
            view = created
            tile.contentView = created
        }
        guard let view else { return }
        let count = active.count
        if abs(view.fraction - fraction) < 0.002 && view.count == count { return }
        view.fraction = fraction
        view.count = count
        tile.display()
    }
}

private final class DockProgressView: NSView {
    var fraction: Double = 0
    var count = 0

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        let bar = NSRect(x: bounds.width * 0.12, y: bounds.height * 0.1, width: bounds.width * 0.76, height: bounds.height * 0.1)
        let radius = bar.height / 2
        NSColor(white: 1, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius).fill()
        let inner = bar.insetBy(dx: bar.height * 0.15, dy: bar.height * 0.15)
        var filled = inner
        filled.size.width = max(inner.height, inner.width * CGFloat(min(1, max(0, fraction))))
        NSColor(kiteHex: 0x434FCF).setFill()
        NSBezierPath(roundedRect: filled, xRadius: inner.height / 2, yRadius: inner.height / 2).fill()
        if count > 1 {
            let text = "\(count)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: bounds.height * 0.2, weight: .bold), .foregroundColor: NSColor.white]
            let size = text.size(withAttributes: attributes)
            let d = max(size.width + bounds.height * 0.1, bounds.height * 0.3)
            let badge = NSRect(x: bounds.maxX - d - bounds.width * 0.02, y: bounds.maxY - d - bounds.height * 0.02, width: d, height: d)
            NSColor(kiteHex: 0x434FCF).setFill()
            NSBezierPath(ovalIn: badge).fill()
            text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attributes)
        }
    }
}

/// A system progress bar animates while the server hasn't supplied a length.
final class DownloadProgressBar: NSProgressIndicator {
    init() {
        super.init(frame: .zero)
        style = .bar
        controlSize = .small
        minValue = 0
        maxValue = 1
        setAccessibilityLabel("Download progress")
    }

    required init?(coder: NSCoder) { fatalError() }

    func display(_ item: DownloadManager.Item) {
        let fraction = item.finished ? 1.0 : item.displayFraction
        isIndeterminate = fraction == nil && !item.isPaused
        if isIndeterminate {
            startAnimation(nil)
        } else {
            stopAnimation(nil)
            doubleValue = fraction ?? 0
        }
    }
}

/// "1.2 MB/s", "3 secs left" style formatting for the downloads bubble.
enum DownloadText {
    static let bytes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func speed(_ bytesPerSecond: Double) -> String { bytes.string(fromByteCount: Int64(bytesPerSecond)) + "/s" }

    static func remaining(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.up))
        func unit(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many) left" }
        if s < 60 { return unit(s, "sec", "secs") }
        if s < 3600 { return unit(s / 60, "min", "mins") }
        if s < 86400 { return unit(s / 3600, "hour", "hours") }
        return unit(s / 86400, "day", "days")
    }

    /// Chrome's status line: "1.2/10 MB, 3 secs left" / "Paused • 1.2/10 MB".
    @MainActor
    static func status(_ item: DownloadManager.Item) -> String {
        let total = item.totalBytes, done = item.completedBytes
        let amount: String = {
            if total > 0 { return "\(bytes.string(fromByteCount: done)) of \(bytes.string(fromByteCount: total))" }
            return done > 0 ? bytes.string(fromByteCount: done) : ""
        }()
        if item.isPaused { return amount.isEmpty ? "Paused" : "Paused • \(amount)" }
        if let message = item.failureMessage { return message }
        if item.failed { return item.progress.isCancelled ? "Canceled" : (item.resumeData != nil ? "Failed • Resume to retry" : "Failed") }
        if item.finished {
            var size = total
            if size == 0, let path = item.destination?.path,
               let value = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 { size = value }
            return (size > 0 ? bytes.string(fromByteCount: size) + " • " : "") + "Done"
        }
        if let stage = item.statusDetail, !stage.isEmpty {
            return done > 0 ? "\(bytes.string(fromByteCount: done)) • \(stage)" : stage
        }
        guard !amount.isEmpty else { return "0 bytes • Starting…" }
        var parts = [amount]
        if item.bytesPerSecond > 0 { parts.append(speed(item.bytesPerSecond)) }
        if let left = item.secondsRemaining { parts.append(remaining(left)) }
        return parts.joined(separator: " • ")
    }
}
