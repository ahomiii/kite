import Foundation

/// The hidden `.kite-<UUID>.download` files that downloads still running or paused write to.
///
/// Each is recorded, by its exact path, before WebKit creates it, so a crash can't leave gigabytes
/// nobody sees in the Downloads folder: the next launch deletes what the record names, and nothing
/// else (folders are never searched for files that look like a download). The record is a file in
/// this profile's own data folder, one per Kite process, locked (flock) while that process runs:
/// another Kite's files are never touched. It exists only while there is a partial file.
///
/// All of it runs on a queue of its own: the folder may be on a slow or sleeping disk.
final class PartialDownloads: @unchecked Sendable {   // state only on `queue`
    static let shared = PartialDownloads(folder: AppPaths.support.appendingPathComponent("Partial Downloads", isDirectory: true))

    private let folder: URL
    private let queue = DispatchQueue(label: "kite.partial-downloads", qos: .userInitiated)
    private var active = Set<String>()
    private var record: URL?
    private var descriptor: Int32 = -1

    init(folder: URL) { self.folder = folder }

    /// Records `file`, then calls `then` on the main thread: WebKit may create it.
    func add(_ file: URL, then: @escaping @MainActor () -> Void) {
        queue.async {
            self.active.insert(file.path)
            self.write(file.path)
            DispatchQueue.main.async { MainActor.assumeIsolated { then() } }
        }
    }

    /// The download is done: its file has its real name now.
    func finished(_ file: URL) {
        queue.async { self.forget(file.path) }
    }

    /// Nothing can continue this download: its file goes.
    func discard(_ file: URL) {
        queue.async {
            Self.delete(file.path)
            self.forget(file.path)
        }
    }

    /// Kite quits: the download list isn't kept, so nothing could continue any of them. Waits
    /// for it, but not long; what is left (a slow disk, a file WebKit had yet to create) is
    /// still recorded for the next launch.
    func discardAllBeforeQuit() {
        let done = DispatchSemaphore(value: 0)
        queue.async {
            for path in self.active where Self.delete(path) { self.forget(path) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// At launch: deletes the files a Kite that crashed or was killed left behind. Without any,
    /// this is one look for a folder that isn't there, off the main thread.
    func cleanLeftovers(then: (@Sendable () -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async { [folder] in
            defer { then?() }
            guard let records = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
            for record in records { Self.clean(record) }
            rmdir(folder.path)   // only when empty
        }
    }

    private static func clean(_ record: URL) {
        let descriptor = Darwin.open(record.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        // Locked: that Kite is still running, and so are its downloads.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        var info = stat()
        guard fstat(descriptor, &info) == 0, let data = try? Data(contentsOf: record) else { return }
        let age = Date().timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec)
        // Just made by another Kite that hasn't locked it yet.
        if data.isEmpty, age < 60 { return }
        // Paths end with a NUL: one cut off by the crash is left out.
        let paths = data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        let gone = paths.map(delete).allSatisfy { $0 }
        // A disk that isn't connected now gets a month to come back.
        if gone || age > 30 * 86_400 { unlink(record.path) }
    }

    /// True when the file is gone (or was never Kite's), false when it may still be there.
    @discardableResult
    private static func delete(_ path: String) -> Bool {
        let file = URL(fileURLWithPath: path)
        guard file.lastPathComponent.hasPrefix(".kite-"), file.pathExtension == "download" else { return true }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return errno == ENOENT && lstat(file.deletingLastPathComponent().path, &info) == 0
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return true }
        return unlink(path) == 0
    }

    private func write(_ path: String) {
        if descriptor < 0 {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = folder.appendingPathComponent(UUID().uuidString)
            descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_EXLOCK | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return }   // no record: the download still works
            record = file
        }
        let bytes = Array(path.utf8) + [0]
        _ = Darwin.write(descriptor, bytes, bytes.count)
    }

    private func forget(_ path: String) {
        guard active.remove(path) != nil, active.isEmpty, descriptor >= 0 else { return }
        if let record { unlink(record.path) }
        Darwin.close(descriptor)
        descriptor = -1
        record = nil
        rmdir(folder.path)
    }
}
