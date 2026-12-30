import Foundation

/// Always-on record of passkey relay requests, so a failure can be read afterwards: one timestamped line per
/// step in ~/Library/Logs/Kite/passkey.log (`<KiteDataDir>/Logs/passkey.log` in test runs), capped at 200 KB with
/// one older copy kept as passkey.1.log. It holds steps, timings, window placement, error names and the requesting
/// host; never options, challenges, user names, credential ids, paths or anything else the page sent. Written off
/// the main thread, and only while the relay does something.
enum PasskeyLog {
    private static let writer = DispatchQueue(label: "PasskeyLog", qos: .utility)
    static let folder: URL = AppPaths.overrideFolder?.appendingPathComponent("Logs", isDirectory: true)
        ?? ProfileContext.id.map { ProfileContext.directory(for: $0).appendingPathComponent("Logs", isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(AppInfo.name)", isDirectory: true)
    static var file: URL { folder.appendingPathComponent("passkey.log") }
    static var older: URL { folder.appendingPathComponent("passkey.1.log") }
    static let limit = 200 * 1024

    static func clear() {
        writer.async {
            for url in [file, older] { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func add(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let line = "\(stamp) \(text)\n"
        writer.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > limit {
                try? FileManager.default.removeItem(at: older)
                try? FileManager.default.moveItem(at: file, to: older)
            }
            let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            if !FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: permissions) else { return }
            }
            try? FileManager.default.setAttributes(permissions, ofItemAtPath: file.path)
            if let handle = try? FileHandle(forWritingTo: file) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
                try? handle.close()
            }
        }
    }

    /// Waits until every line handed over so far is on disk (self-test).
    static func flush() { writer.sync {} }
}
