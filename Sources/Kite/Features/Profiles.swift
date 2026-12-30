import AppKit
import CryptoKit
import WebKit
import Darwin

/// Where this process's profile lives. Read by `AppPaths.support` (any thread).
///
/// Every profile runs as its own Kite process (`-KiteProfile <uuid>`), so the
/// per-profile stores (history, bookmarks, session, reading list, site
/// permissions) simply follow `AppPaths.support`, and its web views use
/// `WKWebsiteDataStore(forIdentifier:)` — separate cookies, storage and cache.
/// The default profile keeps today's paths and the default data store.
enum ProfileContext {
    /// nil → the default profile. Read from process launch arguments only so persisted defaults cannot hijack it.
    static let id: UUID? = LaunchArguments.string("KiteProfile").flatMap(UUID.init(uuidString:))

    /// ~/Library/Application Support/Kite
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(AppInfo.name, isDirectory: true)
    }()

    static var registryRoot: URL { AppPaths.overrideFolder?.appendingPathComponent("Support", isDirectory: true) ?? root }

    static func directory(for id: UUID) -> URL {
        registryRoot.appendingPathComponent("Profiles", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The support directory for this process (AppPaths.support).
    static var supportDirectory: URL { id.map(directory(for:)) ?? root }
}

@MainActor
enum Profiles {
    struct Profile: Codable, Equatable {
        var id: UUID
        var name: String
        var color: String
        var created = Date()
        // Named profiles on different Macs intentionally pair by original name.
        // Renaming the display label must never switch the account being synced.
        var syncName: String?
        var syncKey: String { (syncName ?? name).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    struct Registry: Codable {
        var defaultName = "Personal"
        var defaultColor = "#434FCF"
        var profiles: [Profile] = []

        func available(_ name: String, except id: UUID?) -> Bool {
            let key = name.lowercased()
            return !profiles.contains { $0.id != id && ($0.syncKey == key || $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key) }
                && (id == nil || defaultName.lowercased() != key)
        }

        // Older builds allowed duplicate profile names. Never join two local
        // cookie stores to the same zone, even before the next registry save.
        mutating func isolateDuplicates() {
            var keys = Set<String>()
            for i in profiles.indices {
                if !keys.insert(profiles[i].syncKey).inserted {
                    profiles[i].syncName = "local:" + profiles[i].id.uuidString
                }
            }
        }
    }

    static let colors = ["#434FCF", "#E3462C", "#2E9E5B", "#D97706", "#9333EA", "#0EA5E9", "#DB2777", "#57534E"]

    private static var registryURL: URL { ProfileContext.registryRoot.appendingPathComponent("Profiles.plist") }

    // MARK: Registry

    private static func readRegistry() throws -> Registry {
        do {
            let data = try Data(contentsOf: registryURL)
            var registry = try PropertyListDecoder().decode(Registry.self, from: data)
            registry.isolateDuplicates()
            return registry
        } catch CocoaError.fileReadNoSuchFile { return Registry() }
    }

    static func registry() -> Registry { (try? readRegistry()) ?? Registry() }

    // Every profile runs in a separate process. Serialize read-modify-write
    // and never replace an unreadable registry with an empty one.
    private static func edit<T>(_ change: (inout Registry) throws -> T) throws -> T {
        let path = ProfileContext.registryRoot.appendingPathComponent(".profiles-lock").path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var registry = try readRegistry()
        let result = try change(&registry)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(registry).write(to: registryURL, options: .atomic)
        if !AppPaths.isOverridden {
            DistributedNotificationCenter.default().postNotificationName(changedNotification, object: nil, deliverImmediately: true)
        }
        return result
    }

    enum NameError: LocalizedError {
        case taken
        var errorDescription: String? { "This name is already in use for a profile or its synced sign-ins. Choose another name." }
    }

    /// Display name of a profile (nil = default).
    static func name(of id: UUID?) -> String {
        let registry = registry()
        guard let id else { return registry.defaultName }
        return registry.profiles.first { $0.id == id }?.name ?? "Profile"
    }

    static var currentName: String { name(of: ProfileContext.id) }

    @discardableResult
    static func create(name: String) throws -> Profile {
        try edit { registry in
            let used = Set(registry.profiles.map(\.color) + [registry.defaultColor])
            let color = colors.first { !used.contains($0) } ?? colors[registry.profiles.count % colors.count]
            let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            let label = trimmed.isEmpty ? "Profile \(registry.profiles.count + 2)" : trimmed
            guard registry.available(label, except: nil), registry.defaultName.lowercased() != label.lowercased() else { throw NameError.taken }
            let profile = Profile(id: UUID(), name: label, color: color)
            try FileManager.default.createDirectory(at: ProfileContext.directory(for: profile.id), withIntermediateDirectories: true)
            registry.profiles.append(profile)
            return profile
        }
    }

    static func rename(_ id: UUID?, to name: String) throws {
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !label.isEmpty else { return }
        try edit { registry in
            guard registry.available(label, except: id) else { throw NameError.taken }
            if let id {
                guard let index = registry.profiles.firstIndex(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
                let key = registry.profiles[index].syncKey
                registry.profiles[index].syncName = key
                registry.profiles[index].name = label
            } else { registry.defaultName = label }
        }
        if id == ProfileContext.id { updateDockIcon() }
    }

    enum DeleteError: Error { case running, isDefault, isCurrent, failed }

    static func delete(_ id: UUID, completion: @escaping @MainActor (DeleteError?) -> Void) {
        guard id != ProfileContext.id else { completion(.isCurrent); return }
        guard runningInstance(of: id) == nil else { completion(.running); return }
        let folder = ProfileContext.directory(for: id)
        // The instance lock is taken before the PID file appears. Hold it
        // through removal so a concurrently launching profile cannot be wiped.
        let fd = Darwin.open(folder.appendingPathComponent(".kite-lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { completion(.failed); return }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { completion(.running); return }
        do {
            try edit { registry in
                guard let index = registry.profiles.firstIndex(where: { $0.id == id }) else { throw DeleteError.failed }
                registry.profiles.remove(at: index)
            }
            if !AppPaths.isOverridden { AutofillStore.forgetCards(in: folder) }
            try FileManager.default.removeItem(at: folder)
        } catch { completion(.failed); return }
        guard !AppPaths.isOverridden else { completion(nil); return }
        WKWebsiteDataStore.kiteRemoveStore(forIdentifier: id) { error in
            MainActor.assumeIsolated { completion(error == nil ? nil : .failed) }
        }
    }

    // MARK: Data store

    /// This profile's website data (cookies, storage, cache). A `-KiteDataDir` /
    /// `KITE_PROFILE_DIR` run never shares the real profile's cookies and cache:
    /// off-screen self-tests keep it in memory for that run only; an on-screen run
    /// (a clean profile, e.g. comparing browsers) gets a store of its own, named after
    /// its folder, that lasts from launch to launch like a real profile.
    static let dataStore: WKWebsiteDataStore = {
        // The data-folder override comes first: a test run that also names a profile
        // (`-KiteProfile`) must not open that real profile's cookies and site storage.
        guard let folder = AppPaths.overrideFolder else {
            if let id = ProfileContext.id { return WKWebsiteDataStore.kiteStore(forIdentifier: id) }
            return .default()
        }
        #if DEBUG
        if WebKitPrivate.muteVerificationPages { return .nonPersistent() }
        #endif
        if AppDelegate.isTestBackground { return .nonPersistent() }
        // A named profile inside the override folder gets a store of its own there.
        let scoped = ProfileContext.id.map { folder.appendingPathComponent($0.uuidString) } ?? folder
        return WKWebsiteDataStore.kiteStore(forIdentifier: overrideStoreID(scoped))
    }()

    /// The data store identifier of a `-KiteDataDir` folder (stable across launches).
    static func overrideStoreID(_ folder: URL) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50   // name-based UUID
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: Switching

    private static let activateNotification = Notification.Name("local.kite.profile.activate")
    private static let changedNotification = Notification.Name("local.kite.profiles.changed")
    /// In this process's data folder (`AppPaths.support`: the profile's, or a
    /// `-KiteDataDir` test folder, which then never touches the real profile's file).
    private static var pidFile: URL { AppPaths.support.appendingPathComponent(".kite-pid") }
    private static var lockFile: URL { AppPaths.support.appendingPathComponent(".kite-lock") }
    /// Held (flock) for the life of the process; the kernel releases it on exit, even a crash.
    nonisolated(unsafe) private static var lockDescriptor: Int32 = -1

    /// Takes this profile folder's instance lock. False: another Kite process has it.
    static func acquireInstanceLock() -> Bool {
        guard lockDescriptor < 0 else { return true }
        let fd = Darwin.open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return true }   // unwritable folder: don't refuse to start
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK
            Darwin.close(fd)
            return !busy
        }
        lockDescriptor = fd
        return true
    }

    /// A second launch of a running profile: wake the running process (the same
    /// notification as Profiles.open), pass on web URLs from the command line, quit.
    static func handOffToRunningInstance() -> Never {
        let urls = CommandLine.arguments.dropFirst().filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        if !AppDelegate.isBackground {
            let pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated { app.activate() }
        }
        DistributedNotificationCenter.default().postNotificationName(activateNotification, object: instanceKey,
                                                                      userInfo: ["newWindow": "0", "urls": urls.joined(separator: "\n"),
                                                                                 "headless": AgentHeadless.requested ? "1" : "0"],
                                                                      deliverImmediately: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))   // let the notification go out
        exit(0)
    }

    static func didFinishLaunching() {
        // Let other Kite processes find and wake this profile.
        try? String(getpid()).write(to: pidFile, atomically: true, encoding: .utf8)
        DistributedNotificationCenter.default().addObserver(forName: activateNotification, object: instanceKey,
                                                            queue: .main) { note in
            let newWindow = note.userInfo?["newWindow"] as? String == "1"
            // Only web pages: any local process can post this notification.
            let urls = (note.userInfo?["urls"] as? String ?? "").split(separator: "\n").compactMap { URL(string: String($0)) }
                .filter { $0.scheme == "http" || $0.scheme == "https" }
            let fromHeadless = note.userInfo?["headless"] as? String == "1"
            MainActor.assumeIsolated {
                // A second headless launch (another agent's bridge): nothing to show.
                if fromHeadless { return }
                // The user launched Kite while it ran headless: become the normal app.
                if let app = NSApp.delegate as? AppDelegate, AgentHeadless.userOpened(app) {
                    if !AppDelegate.isBackground { NSApp.activateKite() }
                    if urls.isEmpty && !newWindow { return }
                }
                if urls.isEmpty { activateHere(newWindow: newWindow) }
                for url in urls { (NSApp.delegate as? AppDelegate)?.openExternal(url) }
            }
        }
        if ProfileContext.id != nil { updateDockIcon() }
    }

    /// Quitting: the pid file goes (a later process may get the same pid).
    static func willTerminate() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) == getpid() else { return }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private static func key(_ id: UUID?) -> String { id?.uuidString ?? "default" }

    /// This process's activation key: its profile's, made unique by the data
    /// folder under a `-KiteDataDir` override (a test run never wakes the user's Kite).
    private static var instanceKey: String {
        key(ProfileContext.id) + (AppPaths.isOverridden ? "@" + AppPaths.support.path : "")
    }

    /// The running Kite process of a profile, if any. The pid file can be stale
    /// (a crash, then the pid reused): the process must be Kite, started for that
    /// profile (same `-KiteProfile`, no other data folder).
    static func runningInstance(of id: UUID?) -> NSRunningApplication? {
        if id == ProfileContext.id { return .current }
        if AppPaths.isOverridden { return nil }
        let file = (id.map(ProfileContext.directory(for:)) ?? ProfileContext.root).appendingPathComponent(".kite-pid")
        return instance(pidFile: file, profile: id, dataDir: nil)
    }

    /// The Kite process named in a pid file, started for `id` with `dataDir` as its
    /// `-KiteDataDir` (nil: the real folder).
    private static func instance(pidFile file: URL, profile id: UUID?, dataDir: String?) -> NSRunningApplication? {
        guard let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid != getpid(), let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == Bundle.main.bundleIdentifier || app.executableURL == Bundle.main.executableURL else { return nil }
        if let arguments = processArguments(pid) {
            guard argument("-KiteProfile", in: arguments)?.lowercased() == id?.uuidString.lowercased(),
                  argument("-KiteDataDir", in: arguments) == dataDir else { return nil }
        }
        return app
    }

    // MARK: Links from other apps

    /// Every Kite build has the same bundle id, so macOS may hand a link opened in another
    /// app (a "Log in" button) to any running Kite — also a side instance the user never
    /// sees: a `-KiteDataDir` run (self-tests, benchmarks, an agent's test build). There
    /// the link would open out of sight; a side instance passes it to the user's own Kite
    /// (the default profile in its real folder), which opens it in front as usual, or
    /// starts it with the link when it isn't running. False: open it here — also the
    /// links a side instance was launched with (`open -a <build> <url>`, a clean profile
    /// for comparing browsers): those arrive in its first seconds.
    static func passLinksToUserInstance(_ urls: [URL]) -> Bool {
        let urls = urls.filter { $0.scheme == "http" || $0.scheme == "https" }
        guard !urls.isEmpty, AppPaths.isOverridden || AppDelegate.isTestBackground,
              ProcessInfo.processInfo.systemUptime - launchUptime > 3 else { return false }
        let target = linkTarget
        guard target.folder.standardizedFileURL != AppPaths.support.standardizedFileURL else { return false }
        if let app = instance(pidFile: target.folder.appendingPathComponent(".kite-pid"), profile: nil, dataDir: target.dataDir) {
            if target.dataDir == nil { app.activate() }   // it also brings itself forward when the tab opens
            let key = target.dataDir == nil ? key(nil) : key(nil) + "@" + target.folder.path
            DistributedNotificationCenter.default().postNotificationName(activateNotification, object: key,
                                                                          userInfo: ["newWindow": "0", "urls": urls.map(\.absoluteString).joined(separator: "\n"),
                                                                                     "headless": "0"],
                                                                          deliverImmediately: true)
            logLink("passed \(urls.count) link(s) to Kite pid \(app.processIdentifier)")
            return true
        }
        guard target.dataDir == nil, let appURL = userApp else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true   // not this process again (same bundle id)
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { _, _ in }
        logLink("started \(appURL.path) with \(urls.count) link(s)")
        return true
    }

    /// When this process started (AppDelegate.applicationWillFinishLaunching).
    nonisolated(unsafe) static var launchUptime = ProcessInfo.processInfo.systemUptime

    /// The user's Kite: its real folder, or (debug builds, tests) the `-KiteLinkTargetDir`
    /// folder of another off-screen instance.
    private static var linkTarget: (folder: URL, dataDir: String?) {
        #if DEBUG
        if let dir = LaunchArguments.string("KiteLinkTargetDir") {
            let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
            return (folder.appendingPathComponent("Support", isDirectory: true), dir)
        }
        #endif
        return (ProfileContext.root, nil)
    }

    /// The installed Kite (in /Applications or ~/Applications), not this build.
    private static var userApp: URL? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let own = Bundle.main.bundleURL.standardizedFileURL
        let folders = ["/Applications/", NSHomeDirectory() + "/Applications/"]
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).first { url in
            let path = url.standardizedFileURL.path
            return url.standardizedFileURL != own && folders.contains { path.hasPrefix($0) }
        }
    }

    private static func logLink(_ message: String) {
        guard AppDelegate.isTestBackground else { return }
        FileHandle.standardError.write(Data("Kite: \(message)\n".utf8))
    }

    /// The value after `name` in an argument list.
    private static func argument(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// Another process's argv (KERN_PROCARGS2: argc, the executable path, then the arguments).
    private static func processArguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }    // executable path
        while index < size, buffer[index] == 0 { index += 1 }    // padding
        var arguments: [String] = []
        while arguments.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }

    /// Opens (or brings forward) a window of a profile. nil = default profile.
    static func open(_ id: UUID?, newWindow: Bool = false) {
        if id == ProfileContext.id { activateHere(newWindow: newWindow); return }
        guard !AppPaths.isOverridden else { return }
        if let app = runningInstance(of: id) {
            if !AppDelegate.isBackground { app.activate() }
            DistributedNotificationCenter.default().postNotificationName(activateNotification, object: key(id),
                                                                          userInfo: ["newWindow": newWindow ? "1" : "0"],
                                                                          deliverImmediately: true)
            return
        }
        if let id { try? FileManager.default.createDirectory(at: ProfileContext.directory(for: id), withIntermediateDirectories: true) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        var arguments: [String] = []
        if let id { arguments += ["-KiteProfile", id.uuidString] }
        if AppDelegate.isBackground {
            arguments += ["-KiteBackground", "YES"]
            if let appearance = UserDefaults.standard.string(forKey: "KiteAppearance") { arguments += ["-KiteAppearance", appearance] }
            configuration.activates = false
        }
        configuration.arguments = arguments
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if error != nil { DispatchQueue.main.async { NSSound.beep() } }
        }
    }

    private static func activateHere(newWindow: Bool) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let normal = app.windows.filter { !$0.model.isPrivate && !AgentHeadless.isHiddenWindow($0.window) }
        if newWindow || normal.isEmpty {
            app.newWindow(nil)
        } else if !AppDelegate.isBackground {
            normal.last?.window?.makeKeyAndOrderFront(nil)
        }
        if !AppDelegate.isBackground { NSApp.activateKite() }
    }

    /// "Add Profile…": asks for a name, then opens the new profile's window.
    static func promptForNewProfile() {
        let alert = NSAlert()
        alert.messageText = "Add profile"
        alert.informativeText = "Each profile has its own history, bookmarks, cookies and site data."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            do { open(try create(name: field.stringValue).id) }
            catch { NSApp.presentError(error) }
        }
        if let window = Features.frontController?.window { alert.beginSheetModal(for: window, completionHandler: done) }
        else { done(alert.runModal()) }
    }

    // MARK: Menus

    /// The Profiles menu (menu bar and Brave's app menu), built when opened.
    static func fillMenu(_ menu: NSMenu) {
        let registry = registry()
        let entries: [(UUID?, String, String)] = [(nil, registry.defaultName, registry.defaultColor)]
            + registry.profiles.map { ($0.id, $0.name, $0.color) }
        for (id, name, color) in entries {
            let item = ClosureMenuItem(name) { open(id) }
            item.image = avatar(name: name, color: color, size: 16)
            item.state = id == ProfileContext.id ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("New Window for \(currentName)") { open(ProfileContext.id, newWindow: true) })
        menu.addItem(ClosureMenuItem("Add Profile…") { promptForNewProfile() })
        menu.addItem(ClosureMenuItem("Manage Profiles…") { Features.frontController?.openSettings(section: "profiles") })
    }

    // MARK: Avatar

    static func avatar(name: String, color: String, size: CGFloat) -> NSImage {
        let initial = String(name.trimmingCharacters(in: .whitespaces).first ?? "P").uppercased()
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor(hexString: color).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let font = NSFont.systemFont(ofSize: size * 0.56, weight: .semibold)
            let text = NSAttributedString(string: initial, attributes: [.font: font, .foregroundColor: NSColor.white])
            let textSize = text.size()
            text.draw(at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2))
            return true
        }
    }

    /// A profile process badges its Dock icon with the profile's avatar.
    private static func updateDockIcon() {
        guard let id = ProfileContext.id, let base = NSImage(named: NSImage.applicationIconName)?.copy() as? NSImage else { return }
        let profile = registry().profiles.first { $0.id == id }
        let badge = avatar(name: profile?.name ?? "P", color: profile?.color ?? colors[1], size: 200)
        let size = NSSize(width: 512, height: 512)
        NSApp.applicationIconImage = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: 300, y: 4, width: 208, height: 208)).fill()
            badge.draw(in: NSRect(x: 304, y: 8, width: 200, height: 200))
            return true
        }
    }

    /// Rows for kite://settings.
    static func settingsJSON() -> [[String: Any]] {
        let registry = registry()
        var rows: [[String: Any]] = [["id": "default", "name": registry.defaultName, "color": registry.defaultColor,
                                      "current": ProfileContext.id == nil, "running": runningInstance(of: nil) != nil,
                                      "isDefault": true]]
        for profile in registry.profiles {
            rows.append(["id": profile.id.uuidString, "name": profile.name, "color": profile.color,
                         "current": profile.id == ProfileContext.id, "running": runningInstance(of: profile.id) != nil,
                         "isDefault": false])
        }
        return rows
    }
}

extension NSColor {
    /// "#RRGGBB" → color (gray on bad input).
    convenience init(hexString: String) {
        let hex = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt32(hex, radix: 16) ?? 0x808080
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
