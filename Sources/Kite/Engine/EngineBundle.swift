import Darwin
import Foundation

/// Puts the active engine where Chromium's sandboxed helpers can read it: physically inside the app
/// bundle, `Kite.app/Contents/Frameworks/Chromium Framework.framework` (a symlink fails the helpers'
/// sandbox; measured). The copy is an APFS clone of `versions/<version>/` (`clonefile`: ~0.1 s, no disk
/// used), and a stamp next to it says which version it is, so a launch only clones when the active
/// version changed. Kite's own signature stays valid (the main executable is untouched); the bundle's
/// resource seal doesn't match while the engine is in it, so it is taken out again before Sparkle
/// installs an update (UpdaterController) and when the engine is removed.
///
/// Not main-actor bound: `prepareForLaunch` runs from main.swift before AppKit starts.
enum EngineBundle {
    static let stampName = ".kite-engine-version"

    /// `Contents/Frameworks` of the running app (nil when Kite doesn't run from an .app, e.g. `swift run`).
    static var runningFrameworksFolder: URL? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        return bundle.appendingPathComponent("Contents/Frameworks", isDirectory: true)
    }

    /// Makes sure the running bundle holds a clone of the active engine and returns the framework to
    /// load, or nil (with the reason logged) when there is no engine or the bundle can't take it.
    static func prepareForLaunch() -> URL? {
        guard let folder = runningFrameworksFolder else { log("not running from an app bundle"); return nil }
        guard let version = EngineStore.active?.version, let source = EngineStore.activeDirectory else {
            log("no engine installed")
            return nil
        }
        switch prepare(frameworks: folder, version: version, source: source.appendingPathComponent(EngineStore.frameworkName)) {
        case .success(let url): return url
        case .failure(let reason): log(reason.text); return nil
        }
    }

    struct Reason: Error { var text: String }

    /// `prepareForLaunch` for any `Contents/Frameworks` folder (tests use a scratch bundle).
    static func prepare(frameworks folder: URL, version: String, source: URL) -> Result<URL, Reason> {
        let fm = FileManager.default
        let target = folder.appendingPathComponent(EngineStore.frameworkName, isDirectory: true)
        let stamp = folder.appendingPathComponent(stampName)
        if fm.fileExists(atPath: target.path), (try? String(contentsOf: stamp, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == version {
            return verified(target)
        }
        guard fm.fileExists(atPath: source.path) else { return .failure(Reason(text: "engine \(version) is missing at \(source.path)")) }
        if !fm.fileExists(atPath: folder.path) {
            do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
                return .failure(Reason(text: "can't create \(folder.path): \(error.localizedDescription)"))
            }
        }
        guard fm.isWritableFile(atPath: folder.path) else {
            return .failure(Reason(text: "the app bundle isn't writable (\(folder.path)); move Kite to a folder you can write to, such as Applications"))
        }
        // Clone next to the target, then swap it in: a launch that dies halfway never leaves half an engine.
        let staging = folder.appendingPathComponent(".kite-engine-\(UUID().uuidString)", isDirectory: true)
        if clonefile(source.path, staging.path, UInt32(CLONE_NOFOLLOW)) != 0 {
            let cloneError = String(cString: strerror(errno))
            do { try fm.copyItem(at: source, to: staging) } catch {
                try? fm.removeItem(at: staging)
                return .failure(Reason(text: "can't copy the engine into the bundle (clone: \(cloneError); copy: \(error.localizedDescription))"))
            }
            log("clone failed (\(cloneError)); copied instead")
        }
        try? fm.removeItem(at: stamp)
        removeQuietly(target)
        do { try fm.moveItem(at: staging, to: target) } catch {
            try? fm.removeItem(at: staging)
            return .failure(Reason(text: "can't move the engine into place: \(error.localizedDescription)"))
        }
        try? (version + "\n").write(to: stamp, atomically: true, encoding: .utf8)
        return verified(target)
    }

    /// Ardia's signature, checked on the copy that will be loaded (EngineVerifier.verifyForLaunch); a
    /// copy that fails it is taken out of the bundle again.
    private static func verified(_ framework: URL) -> Result<URL, Reason> {
        do {
            try EngineVerifier.verifyForLaunch(at: framework)
            return .success(framework)
        } catch {
            remove(frameworks: framework.deletingLastPathComponent())
            return .failure(Reason(text: "refused the engine: " + ((error as? LocalizedError)?.errorDescription ?? "\(error)")))
        }
    }

    /// Takes the engine out of the running bundle (before a Sparkle update installs, when the engine is
    /// removed). Harmless when it isn't there. The next Chromium launch clones it back.
    static func removeFromBundle() {
        guard let folder = runningFrameworksFolder else { return }
        remove(frameworks: folder)
    }

    static func remove(frameworks folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(stampName))
        removeQuietly(folder.appendingPathComponent(EngineStore.frameworkName, isDirectory: true))
        // Leftovers of a launch that stopped while cloning.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".kite-engine-") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The version in the running bundle (its stamp), nil when none is.
    static var bundledVersion: String? {
        guard let folder = runningFrameworksFolder,
              FileManager.default.fileExists(atPath: folder.appendingPathComponent(EngineStore.frameworkName).path) else { return nil }
        return (try? String(contentsOf: folder.appendingPathComponent(stampName), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// WebKit launches: an engine left in the bundle after it was uninstalled goes.
    static func cleanUpIfUninstalled() {
        guard !EngineStore.isInstalled, bundledVersion != nil || runningFrameworksFolder.map({
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(EngineStore.frameworkName).path)
        }) == true else { return }
        removeFromBundle()
    }

    /// Renames first, then deletes: the framework's name is free at once even if deleting takes a moment.
    private static func removeQuietly(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil else { return }
        let aside = url.deletingLastPathComponent().appendingPathComponent(".kite-engine-old-\(UUID().uuidString)")
        if (try? fm.moveItem(at: url, to: aside)) != nil { try? fm.removeItem(at: aside) } else { try? fm.removeItem(at: url) }
    }

    private static func log(_ text: String) {
        FileHandle.standardError.write(Data("Kite engine: \(text)\n".utf8))
    }
}
