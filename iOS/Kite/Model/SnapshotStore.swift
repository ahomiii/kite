import UIKit
import ImageIO

/// Tab overview snapshots without holding a full-screen bitmap per tab. A snapshot is
/// taken at most `maxPixelWidth` wide (WebKit renders it at that size), kept decoded in a
/// cost-limited cache, and stored JPEG-compressed: on disk (Caches/Snapshots) for normal
/// tabs, in memory only for private tabs (never written). `Tab.snapshot` reads and writes
/// through here, so the tab overview keeps using `tab.snapshot`.
///
/// Before: every tab that had been on screen held a `UIImage` of 440 pt at the screen scale
/// (iPhone: 1320 × 2870 px ≈ 15 MB decoded) for as long as the app ran.
///
/// A snapshot whose JPEG is still being written stays readable (`writing`) until the file is
/// there: going to the background takes a snapshot and drops the decoded cache in the same
/// moment, and a read in between used to find neither, mark the tab as having none, and
/// show its placeholder from then on. Writes finish in a background task (the app is
/// suspended right after it leaves the screen). Files live in Application Support (not
/// Caches, which iOS empties when storage runs low), excluded from backups.
@MainActor
final class SnapshotStore {
    static let shared = SnapshotStore()

    /// Widest snapshot kept, in pixels (an iPad overview card is ~360 pt @2x; an iPhone
    /// card ~180 pt @3x).
    static let maxPixelWidth: CGFloat = 720
    /// Decoded snapshots kept in memory, in bytes.
    static let memoryLimit = 32 * 1024 * 1024
    static let jpegQuality: CGFloat = 0.72

    private let cache = NSCache<NSUUID, UIImage>()
    /// Private tabs' compressed snapshots (memory only).
    private var privateData: [UUID: Data] = [:]
    /// Tabs known to have no snapshot (no disk lookup each time the overview asks).
    private var missing: Set<UUID> = []
    /// Snapshots whose JPEG isn't written yet (or, private, not yet compressed), with the
    /// store call that made them (a newer call or a removal wins).
    private var writing: [UUID: (image: UIImage, generation: Int)] = [:]
    private var generation = 0
    private let queue = DispatchQueue(label: "kite.snapshots", qos: .utility)

    static let directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snapshots", isDirectory: true)
    /// Where earlier builds kept them (moved over once).
    private static let oldDirectory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snapshots", isDirectory: true)

    init() {
        cache.totalCostLimit = Self.memoryLimit
        cache.countLimit = 40
        let directory = Self.directory, old = Self.oldDirectory
        // First on the queue: every write and read of a file comes after it.
        queue.async {
            let files = FileManager.default
            try? files.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = directory
            try? url.setResourceValues(values)
            guard let moved = try? files.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) else { return }
            for file in moved { try? files.moveItem(at: file, to: directory.appendingPathComponent(file.lastPathComponent)) }
            try? files.removeItem(at: old)
        }
    }

    private func file(_ id: UUID) -> URL { Self.directory.appendingPathComponent(id.uuidString + ".jpg") }

    private static func cost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    func image(for id: UUID, isPrivate: Bool) -> UIImage? {
        if let image = cache.object(forKey: id as NSUUID) { return image }
        if let pending = writing[id] { return pending.image }
        if missing.contains(id) { return nil }
        if !isPrivate, !migrated { queue.sync {}; migrated = true }   // files moved over first
        let data = isPrivate ? privateData[id] : try? Data(contentsOf: file(id), options: .mappedIfSafe)
        // UIImage(data:) decodes when first drawn, not here.
        guard let data, let image = UIImage(data: data, scale: UIScreen.main.scale) else {
            missing.insert(id)
            return nil
        }
        cache.setObject(image, forKey: id as NSUUID, cost: Self.cost(image))
        return image
    }

    /// The first disk read waits for the move out of Caches (once per launch, in `init`).
    private var migrated = false

    func store(_ image: UIImage?, for id: UUID, isPrivate: Bool) {
        guard let original = image else { remove(id); return }
        let image = Self.downscaled(original)
        missing.remove(id)
        cache.setObject(image, forKey: id as NSUUID, cost: Self.cost(image))
        generation += 1
        let mine = generation
        writing[id] = (image, mine)
        let url = file(id)
        // Finishes even if the app leaves the screen now (a few hundred ms at most).
        let finished = Self.backgroundTask()
        queue.async {
            let data = image.jpegData(compressionQuality: Self.jpegQuality)
            if let data, !isPrivate {
                try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let store = SnapshotStore.shared
                    if store.writing[id]?.generation == mine {
                        store.writing[id] = nil
                        if isPrivate, let data { store.privateData[id] = data }
                    }
                    finished()
                }
            }
        }
    }

    /// Keeps the app running in the background until the returned closure is called (or
    /// iOS's time is up); calling it again does nothing.
    static func backgroundTask() -> @MainActor () -> Void {
        var task = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor () -> Void = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "Kite tab snapshot") { MainActor.assumeIsolated { end() } }
        return end
    }

    func remove(_ id: UUID) {
        cache.removeObject(forKey: id as NSUUID)
        privateData[id] = nil
        writing[id] = nil
        missing.insert(id)
        let url = file(id)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Private tabs are gone: their snapshots too.
    func forgetPrivate(_ ids: [UUID]) { for id in ids { remove(id) } }

    /// Memory pressure / background: decoded snapshots go (they come back from disk; one
    /// still being written stays until its file is there).
    func trimMemory() {
        cache.removeAllObjects()
        missing.removeAll()
    }

    /// Files of tabs no saved window has any more (closed while another launch ran, a
    /// discarded scene): deleted in the background, a while after launch.
    func pruneOrphans(keeping live: Set<UUID>) {
        let sessions = SessionStore.directory
        let directory = Self.directory
        queue.async {
            var keep = live
            let decoder = PropertyListDecoder()
            for url in (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? [] {
                guard let data = try? Data(contentsOf: url),
                      let record = try? decoder.decode(SessionStore.WindowRecord.self, from: data) else { continue }
                keep.formUnion(record.tabs.map(\.id))
            }
            for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), !keep.contains(id) else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// An image wider than `maxPixelWidth` (set by code other than `TabSnapshots`), redrawn
    /// smaller.
    static func downscaled(_ image: UIImage) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        guard pixelWidth > maxPixelWidth + 1 else { return image }
        let factor = maxPixelWidth / pixelWidth
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        let size = CGSize(width: (image.size.width * factor).rounded(), height: (image.size.height * factor).rounded())
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
}

extension TabSnapshots {
    static func trimMemory() { SnapshotStore.shared.trimMemory() }

    /// `WKSnapshotConfiguration.snapshotWidth` (points) that renders `maxPixelWidth` pixels.
    static func snapshotWidth(for viewWidth: CGFloat, scale: CGFloat) -> CGFloat {
        min(viewWidth, SnapshotStore.maxPixelWidth / max(scale, 1))
    }
}
