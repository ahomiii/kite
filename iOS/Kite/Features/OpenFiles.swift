import Foundation

/// Files other apps hand to Kite (Files, Mail, Share ▸ Kite): HTML, web archives, PDF,
/// plain text and images, declared as document types in iOS/project.yml. The file is
/// copied into Kite's caches (a copy the web view may always read, which survives the
/// sender's temporary file and a relaunch with the tab restored) and opened in a tab.
enum OpenFiles {
    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Opened", isDirectory: true)
    }

    /// Copies older than this are removed when a new file comes in.
    static let keep: TimeInterval = 30 * 86_400

    /// The URL to open for `url`: a file becomes Kite's own copy (nil if it can't be read);
    /// anything else is returned as is.
    static func openable(_ url: URL) -> URL? {
        guard url.isFileURL else { return url }
        let downloads = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        if url.standardizedFileURL.path.hasPrefix(downloads) || url.standardizedFileURL.path.hasPrefix(folder.path) { return url }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        prune()
        let target = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let copy = target.appendingPathComponent(url.lastPathComponent)
            var error: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { readable in
                do { try FileManager.default.copyItem(at: readable, to: copy) } catch { copyError = error }
            }
            if let failure = error ?? copyError { throw failure }
            return copy
        } catch {
            try? FileManager.default.removeItem(at: target)
            return nil
        }
    }

    /// What a page loaded from `file` may read: the folder of Kite's copy (it holds only that
    /// file), else the file alone (never Documents with every download in it).
    static func readAccess(for file: URL) -> URL {
        let parent = file.deletingLastPathComponent().standardizedFileURL
        return parent.deletingLastPathComponent().path == folder.standardizedFileURL.path ? parent : file
    }

    private static func prune() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let folders = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        for item in folders {
            let date = (try? item.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(date) > keep { try? FileManager.default.removeItem(at: item) }
        }
    }
}
