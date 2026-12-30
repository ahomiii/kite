import Foundation
import ObjectiveC

/// Test and benchmark runs (`-KiteDataDir <dir>` or `KITE_PROFILE_DIR`) keep their
/// user defaults in `<dir>/defaults.plist` instead of the app's real domain, so
/// self-tests never change the user's settings and parallel runs can't change
/// each other's. Swaps `+[NSUserDefaults standardUserDefaults]` (also used by
/// AppKit for window frames etc.) before anything reads a default.
///
/// A suite named by a path has a catch (seen on macOS 27.2): a key that was already in
/// the file when the suite loaded it keeps reading its loaded value for the rest of the
/// run, whatever is written to it since (the writes do reach the file). So a test that
/// turned a stored setting off read it as still on, and settings lagged a run behind.
/// Keys first written in the run read back correctly, so the saved values are moved
/// aside and written back key by key before anything reads a default.
enum IsolatedDefaults {
    nonisolated(unsafe) private static var store: UserDefaults?
    /// The persistent domain the app's defaults are written to (the isolated
    /// plist's path in test runs, else the bundle identifier).
    nonisolated(unsafe) private(set) static var domainName = Bundle.main.bundleIdentifier ?? ""

    static func installIfNeeded() {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard let dir = (arguments["KiteDataDir"] as? String) ?? ProcessInfo.processInfo.environment["KITE_PROFILE_DIR"],
              !dir.isEmpty else { return }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("defaults").path
        let saved = takeSaved(path)
        guard let defaults = UserDefaults(suiteName: path),
              let method = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else { return }
        for (key, value) in saved.values { defaults.set(value, forKey: key) }
        if let moved = saved.moved { try? FileManager.default.removeItem(at: moved) }
        // macOS's own window restoration is not Kite's session (that is `restoreSession`): with several
        // test Kites launching at once, AppKit sometimes took one for a launch that crashed while reopening
        // windows and asked, in a modal alert nobody could answer, whether to reopen them. The run hung.
        defaults.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
        store = defaults
        domainName = path
        let block: @convention(block) (AnyObject) -> UserDefaults = { _ in IsolatedDefaults.store! }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// The run's saved defaults, with the plist moved to `defaults.loading.plist` until they are written back
    /// (a run stopped in between finds them there next time).
    private static func takeSaved(_ path: String) -> (values: [String: Any], moved: URL?) {
        let fm = FileManager.default
        let file = URL(fileURLWithPath: path + ".plist")
        let moved = URL(fileURLWithPath: path + ".loading.plist")
        if fm.fileExists(atPath: moved.path) {
            if let values = NSDictionary(contentsOf: moved) as? [String: Any] {
                try? fm.removeItem(at: file)
                return (values, moved)
            }
            try? fm.removeItem(at: moved)
        }
        guard let values = NSDictionary(contentsOf: file) as? [String: Any], !values.isEmpty,
              (try? fm.moveItem(at: file, to: moved)) != nil else { return ([:], nil) }
        return (values, moved)
    }
}
