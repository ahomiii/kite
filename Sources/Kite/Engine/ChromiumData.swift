import Foundation

/// Deleting what the Chromium engine keeps for this profile: its own history, cookies and site data, cache and site
/// settings. WebKit's data store knows nothing of these, so every "delete" of Kite's comes through here too.
///
/// While Chromium runs, its own remover does the work. While it doesn't (Kite is on WebKit but Chromium was used
/// before), whole kinds of data are deleted as files at once, and the request is also kept in a file next to the
/// profile and carried out when Chromium starts the next time, for what can't be told apart from outside.
@MainActor
enum ChromiumData {
    /// The names of the engine's `ac_browsing_data_clear`.
    enum Kind: String, Codable { case history, siteData, cache, siteSettings }

    struct Request: Codable, Equatable {
        var kinds: [Kind] = []
        var since: Date?
        /// Only these sites' data (nil: every site; `kinds` then says what).
        var sites: [String]?
    }

    /// Longer than any clearing takes; an engine that never answers must not leave the dialog waiting.
    static var timeout: TimeInterval = 60

    static var pendingFile: URL { EngineStore.userDataDirectory.appendingPathComponent("Kite Clear.json") }
    private static var profileFolder: URL { EngineStore.userDataDirectory.appendingPathComponent("Default", isDirectory: true) }
    /// Chromium was used in this profile, so there may be something to delete.
    private static var hasProfile: Bool { FileManager.default.fileExists(atPath: EngineStore.userDataDirectory.path) }

    /// Deletes `kinds` changed after `since` (nil: all of it). `completion(false)`: the engine couldn't.
    static func clear(_ kinds: [Kind], since: Date? = nil, completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
        perform(Request(kinds: kinds, since: since), completion)
    }

    /// Deletes everything `sites` (domains) stored, with their subdomains.
    static func clear(sites: [String], isPrivate: Bool = false, completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
        // A private page's data is only in memory: nothing to keep for later.
        if isPrivate, ChromiumRuntime.shared.privateProfile == nil { completion(true); return }
        perform(Request(sites: sites), isPrivate: isPrivate, completion)
    }

    /// Takes single addresses out of the engine's history (`HistoryStore.delete(urls:)`).
    static func forgetHistory(of urls: [String]) {
        guard !urls.isEmpty, hasProfile else { return }
        guard let path = runningProfile else {
            // Not worth keeping the deleted addresses in a file for later: Kite shows its own history, never this one.
            clear([.history])
            return
        }
        Task { _ = try? await ArdiaServices.call("ac_history_delete_urls", profile: path, ["urls": urls]) }
    }

    /// Chromium started: what was deleted while it didn't run.
    static func start() {
        let file = pendingFile
        guard let data = try? Data(contentsOf: file) else { return }
        let requests = (try? JSONDecoder().decode([Request].self, from: data)) ?? []
        Task {
            var failed: [Request] = []
            for request in requests where !(await run(request)) { failed.append(request) }
            if failed.isEmpty { try? FileManager.default.removeItem(at: file) }
            else { try? JSONEncoder().encode(failed).write(to: file, options: .atomic) }
        }
    }

    private static var runningProfile: String? {
        guard ChromiumRuntime.shared.isStarted else { return nil }
        return ChromiumRuntime.shared.defaultProfile?.path
    }

    private static func perform(_ request: Request, isPrivate: Bool = false, _ completion: @escaping @MainActor (Bool) -> Void) {
        guard hasProfile, !(request.kinds.isEmpty && (request.sites ?? []).isEmpty) else { completion(true); return }
        guard ChromiumRuntime.shared.isStarted else {
            deleteFiles(for: request)
            completion(keep(request))
            return
        }
        var answered = false
        let answer: @MainActor (Bool) -> Void = { ok in
            guard !answered else { return }
            answered = true
            completion(ok)
        }
        Task { answer(await run(request, isPrivate: isPrivate)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { answer(false) } }
    }

    private static func run(_ request: Request, isPrivate: Bool = false) async -> Bool {
        guard let path = runningProfile else { return false }
        do {
            if let sites = request.sites {
                var ok = true
                for site in sites {
                    var args: [String: Any] = ["origin": "https://\(site)"]
                    if isPrivate { args["offTheRecord"] = true }
                    let answer = try await ArdiaServices.call("ac_site_data_clear", profile: path, args)
                    // Names that are no website (a local file's data) are WebKit's only.
                    if site.contains("."), answer["cookies"] as? Bool == false || answer["storage"] as? Bool == false { ok = false }
                }
                return ok
            }
            var args: [String: Any] = ["types": request.kinds.map(\.rawValue)]
            if let since = request.since { args["since"] = since.timeIntervalSince1970 * 1000 }
            return try await ArdiaServices.call("ac_browsing_data_clear", profile: path, args)["ok"] as? Bool == true
        } catch {
            NSLog("Kite: Chromium's data couldn't be deleted: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: While Chromium isn't running

    private static func keep(_ request: Request) -> Bool {
        var requests = (try? Data(contentsOf: pendingFile)).flatMap { try? JSONDecoder().decode([Request].self, from: $0) } ?? []
        if !requests.contains(request) { requests.append(request) }
        guard let data = try? JSONEncoder().encode(requests) else { return false }
        return (try? data.write(to: pendingFile, options: .atomic)) != nil
    }

    /// Chromium may not start for a long time, or never again: what is a file of its own goes now.
    private static func deleteFiles(for request: Request) {
        guard request.since == nil, request.sites == nil else { return }
        let files = FileManager.default
        var doomed: [URL] = []
        let entries = (try? files.contentsOfDirectory(atPath: profileFolder.path)) ?? []
        for name in entries {
            let history = ["History", "Visited Links", "Top Sites", "Shortcuts", "Favicons", "Sessions"].contains { name.hasPrefix($0) }
            let siteData = ["Cookies", "Session Storage"].contains { name.hasPrefix($0) }
            if request.kinds.contains(.history) && history || request.kinds.contains(.siteData) && siteData {
                doomed.append(profileFolder.appendingPathComponent(name))
            }
        }
        if request.kinds.contains(.siteData) {
            for name in ["Cookies", "Cookies-journal"] { doomed.append(profileFolder.appendingPathComponent("Network/\(name)")) }
            // Websites' databases; an extension's (the ad blocker's) stay.
            let databases = profileFolder.appendingPathComponent("IndexedDB", isDirectory: true)
            for name in (try? files.contentsOfDirectory(atPath: databases.path)) ?? [] where name.hasPrefix("http") {
                doomed.append(databases.appendingPathComponent(name))
            }
        }
        if request.kinds.contains(.cache) {
            for folder in [profileFolder, cacheFolder] {
                for name in ["Cache", "Code Cache"] { doomed.append(folder.appendingPathComponent(name, isDirectory: true)) }
            }
        }
        for url in doomed { try? files.removeItem(at: url) }
    }

    /// Chromium keeps the cache of a profile in ~/Library/Application Support/X in ~/Library/Caches/X.
    private static var cacheFolder: URL {
        let path = profileFolder.path
        guard let support = files(.applicationSupportDirectory), let caches = files(.cachesDirectory), path.hasPrefix(support + "/") else { return profileFolder }
        return URL(fileURLWithPath: caches + path.dropFirst(support.count), isDirectory: true)
    }

    private static func files(_ directory: FileManager.SearchPathDirectory) -> String? {
        FileManager.default.urls(for: directory, in: .userDomainMask).first?.path
    }
}
