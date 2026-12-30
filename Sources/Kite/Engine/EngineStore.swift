import Foundation

/// Where the downloaded Chromium engine lives (docs/chromium-engine.md, "Files").
///
///     <registryRoot>/Engine/                     ProfileContext.registryRoot (a test run's KiteDataDir/Support)
///         active.json                           {"version": "0.2.52", "installed": <date>}
///         versions/<version>/
///             Chromium Framework.framework      Ardia's engine, as signed by Ardia (team U5L5T3NGVV)
///             Extensions/ublock/                Ardia's patched uBlock Origin (the Chromium ad blocker's engine)
///             engine.json                       version, source URL, sha256, Chromium version, installed date
///
/// At launch the active version's framework is cloned (APFS clone: instant, no extra disk) into
/// Kite.app/Contents/Frameworks, the one place Chromium's sandbox lets its helpers read it from
/// (EngineBundle). The user-data directory of each Kite profile is `AppPaths.support/Chromium`.
enum EngineStore {
    static let frameworkName = "Chromium Framework.framework"
    /// Ardia's Apple Developer team: every engine Kite installs must be signed by it.
    static let ardiaTeamID = "U5L5T3NGVV"

    static var root: URL { ProfileContext.registryRoot.appendingPathComponent("Engine", isDirectory: true) }
    static var versionsRoot: URL { root.appendingPathComponent("versions", isDirectory: true) }
    static var activeFile: URL { root.appendingPathComponent("active.json") }

    struct Active: Codable, Equatable, Sendable {
        var version: String
        var installed: Date
    }

    /// `versions/<version>/engine.json`: where an installed engine came from (EngineInstaller).
    struct Info: Codable, Equatable, Sendable {
        var version: String
        /// The zip it was installed from (a GitHub release asset, or a local fixture in tests).
        var source: String
        /// SHA-256 of that zip, hex.
        var sha256: String
        /// The framework's CFBundleShortVersionString (Chromium's version, e.g. "159.0.8154.112").
        var chromiumVersion: String
        var installed: Date
    }

    static func infoFile(for version: String) -> URL { directory(for: version).appendingPathComponent("engine.json") }

    static func info(for version: String) -> Info? {
        guard let data = try? Data(contentsOf: infoFile(for: version)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Info.self, from: data)
    }

    static func writeInfo(_ info: Info) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: infoFile(for: info.version), options: .atomic)
    }

    /// Versions on disk with a framework, newest first (by install date, then by name).
    static var installedVersions: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: versionsRoot.path)) ?? []
        let complete = names.filter { !$0.hasPrefix(".") && isValidVersion($0)
            && FileManager.default.fileExists(atPath: directory(for: $0).appendingPathComponent(frameworkName).path) }
        return complete.sorted { a, b in
            let da = info(for: a)?.installed ?? .distantPast, db = info(for: b)?.installed ?? .distantPast
            return da != db ? da > db : a.compare(b, options: .numeric) == .orderedDescending
        }
    }

    /// A version string Kite accepts as a folder name: "0.2.52", "1.0.0-rc.1" (letters, digits, . - _).
    static func isValidVersion(_ version: String) -> Bool {
        !version.isEmpty && version.count <= 64 && version.first != "." && !version.contains("..")
            && version.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// The engine `version` has started once: every other version but the active one goes (until now
    /// they were kept so a bad update could be rolled back). Call it after Chromium started from `version`.
    /// The active one stays even when it is newer (EngineUpdater switched while this one ran).
    static func confirmLaunched(_ version: String) {
        let keep: Set<String> = [version, active?.version].compactMap { $0 }.reduce(into: []) { $0.insert($1) }
        for other in installedVersions where !keep.contains(other) {
            try? FileManager.default.removeItem(at: directory(for: other))
        }
    }

    /// The active engine failed to start: switch back to the newest other installed version and delete the
    /// failing one. Returns the version now active (nil: nothing to go back to; active.json is left alone).
    @discardableResult
    static func rollBack() -> String? {
        guard let failing = active?.version,
              let previous = installedVersions.first(where: { $0 != failing }) else { return nil }
        do { try setActive(Active(version: previous, installed: Date())) } catch { return nil }
        try? FileManager.default.removeItem(at: directory(for: failing))
        return previous
    }

    /// Downloads and unpacked archives in progress (EngineInstaller), on the same volume as `versions`
    /// so a finished install is moved in, not copied.
    static var stagingRoot: URL { root.appendingPathComponent("staging", isDirectory: true) }

    static var active: Active? {
        guard let data = try? Data(contentsOf: activeFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Active.self, from: data)
    }

    static func setActive(_ value: Active?) throws {
        guard let value else { try? FileManager.default.removeItem(at: activeFile); return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(value).write(to: activeFile, options: .atomic)
    }

    static func directory(for version: String) -> URL {
        versionsRoot.appendingPathComponent(version, isDirectory: true)
    }

    /// The installed engine's folder, if one is installed and complete.
    static var activeDirectory: URL? {
        guard let version = active?.version else { return nil }
        let dir = directory(for: version)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(frameworkName).path) ? dir : nil
    }

    static var isInstalled: Bool { activeDirectory != nil }

    /// uBlock Origin shipped with the active engine (nil: none, then Chromium tabs aren't blocked).
    static var uBlockDirectory: URL? {
        guard let dir = activeDirectory?.appendingPathComponent("Extensions/ublock", isDirectory: true),
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) else { return nil }
        return dir
    }

    /// The framework inside the running app bundle (what dlopen loads).
    static var bundledFramework: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            .appendingPathComponent(frameworkName, isDirectory: true)
    }

    /// The Chromium user-data directory of this Kite profile.
    static var userDataDirectory: URL { AppPaths.support.appendingPathComponent("Chromium", isDirectory: true) }
}
