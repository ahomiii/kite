import AppKit

/// Kite's bundle identifier moved from `local.kite.browser` (another developer team) to
/// `com.arturberkovics.kite` (the owner's team) in 0.1.6. macOS files some of an app's data
/// under its identifier; the first launch under the new one brings it over, once, before
/// anything reads it (main.swift):
///
/// * preferences (`~/Library/Preferences/local.kite.browser.plist`): keys the new domain lacks;
/// * website data: `~/Library/WebKit/<id>` (site storage, profiles' stores) and
///   `~/Library/HTTPStorages/<id>` (+ `.binarycookies`): sign-ins stay. Copied as APFS clones,
///   so it is instant and takes no extra space; the originals stay until the owner deletes them.
///
/// Not carried over: caches (rebuilt), saved passwords (tied to the signing team: import them
/// again), iCloud login sync's server state (a new container: this Mac joins it fresh), and
/// the default-browser choice (asked again once, when Kite was the default).
enum IdentifierMigration {
    static let oldID = "local.kite.browser"
    private static let doneKey = "identifierMigration.done"
    private static let askDefaultKey = "identifierMigration.askDefaultBrowser"

    /// Normal launches of the app only: never isolated test runs (their own data folder).
    /// `AppPaths.isOverridden` covers `KITE_PROFILE_DIR` too (the bench harness): such a run
    /// has fresh isolated defaults (`doneKey` never set), so it would migrate on every launch
    /// and delete the user's real LoginSync state below each time.
    @MainActor static func runIfNeeded() {
        guard let newID = Bundle.main.bundleIdentifier, newID != oldID, Bundle.main.bundleURL.pathExtension == "app",
              !AppPaths.isOverridden, !AppDelegate.isTestBackground else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        // Preferences: what the new domain doesn't have yet (it may already hold a few keys).
        let skip: Set<String> = ["passwords.legacyCopiedOnce", doneKey, askDefaultKey]
        if let keys = CFPreferencesCopyKeyList(oldID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String],
           let old = CFPreferencesCopyMultiple(keys as CFArray, oldID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] {
            for (key, value) in old where !skip.contains(key) && defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }

        // Website data (cookies, local storage, profiles' stores): APFS clones.
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        for (folder, name) in [("WebKit", oldID), ("HTTPStorages", oldID), ("HTTPStorages", oldID + ".binarycookies")] {
            let from = library.appendingPathComponent(folder).appendingPathComponent(name)
            let to = library.appendingPathComponent(folder).appendingPathComponent(name.replacingOccurrences(of: oldID, with: newID))
            guard fm.fileExists(atPath: from.path) else { continue }
            if !fm.fileExists(atPath: to.path) { try? fm.copyItem(at: from, to: to); continue }
            // Already there (a launch that couldn't migrate made it, e.g. only ContentRuleLists):
            // add what it lacks, never overwrite.
            for item in (try? fm.contentsOfDirectory(atPath: from.path)) ?? [] where !fm.fileExists(atPath: to.appendingPathComponent(item).path) {
                try? fm.copyItem(at: from.appendingPathComponent(item), to: to.appendingPathComponent(item))
            }
        }

        // iCloud login sync: its saved server state (change tokens, what was already sent) belongs
        // to the old container. Without it this Mac joins the new one like a new device.
        let support = library.appendingPathComponent("Application Support/Kite")
        if let files = fm.enumerator(at: support, includingPropertiesForKeys: nil) {
            for case let file as URL in files where file.deletingLastPathComponent().lastPathComponent == "LoginSync"
                && ["cloudkit", "state"].contains(file.pathExtension) {
                try? fm.removeItem(at: file)
            }
        }

        // The default browser is chosen per identifier: when it was Kite, ask once to keep it.
        // LaunchServices still names the old identifier even though that app is gone (an update
        // replaced it), so ask it for the identifier, not for an app.
        if let handler = LSCopyDefaultHandlerForURLScheme("https" as CFString)?.takeRetainedValue() as String?,
           handler.lowercased() == oldID {
            defaults.set(true, forKey: askDefaultKey)
        }
    }

    /// A few seconds after launch (AppDelegate): the system asks whether Kite stays the default browser.
    @MainActor static func askDefaultBrowserIfNeeded() {
        guard UserDefaults.standard.bool(forKey: askDefaultKey) else { return }
        UserDefaults.standard.removeObject(forKey: askDefaultKey)
        guard !DefaultBrowser.isDefault else { return }
        DefaultBrowser.makeDefault { _ in }
    }
}
