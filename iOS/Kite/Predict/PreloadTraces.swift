import CryptoKit
import Foundation
import WebKit

/// What a page loaded ahead of time and never opened leaves behind (docs/ios-preload.md,
/// "Traces"): its site's cookies, cache and storage, from a site that is in no history.
///
/// - Dropped without being opened, a hidden page's site (the host it was asked for and where
///   it ended up) is noted. 10 s after the last such drop, the website data of every noted site
///   is removed, unless the user has the site in History, a tab shows it or another hidden
///   page holds it (removing a site the user uses would sign them out).
/// - Until removed, the noted sites are kept in the Predict folder as salted hashes of their
///   domains (`traces`, one 16-hex-digit hash per line), so a run that ends first is cleaned up
///   by the next one, or by "Forget What Kite Learned": data records are matched by hashing
///   their names, never by a list of hosts on disk.
/// - Third parties the page loaded (an analytics script's cookies) are not attributed to it
///   and stay (they are partitioned under the page's site by WebKit's tracking prevention).
@MainActor
enum PreloadTraces {
    /// Sites noted in this run, not yet removed (hosts, lowercased, no "www.").
    private static var pending: Set<String> = []
    private static var cleanup: DispatchWorkItem?
    static var delay: TimeInterval = 10
    private static let io = DispatchQueue(label: "kite.preload-traces", qos: .utility)

    private static var fileURL: URL { Predict.directory.appendingPathComponent("traces") }
    private static var saltURL: URL { Predict.directory.appendingPathComponent("traces.salt") }

    /// A hidden page went without being opened.
    static func noteUnopened(_ urls: [URL?]) {
        let hosts = Set(urls.compactMap { $0.flatMap(site) })
        guard !hosts.isEmpty else { return }
        pending.formUnion(hosts)
        let hashes = hosts.flatMap(suffixes).map(hash)
        let file = fileURL
        io.async {
            var lines = Set((try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
            let before = lines.count
            lines.formUnion(hashes)
            guard lines.count != before else { return }
            try? lines.sorted().joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        cleanup?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { removePending() } }
        cleanup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The site of `url` ("news.example.com" for https://www.news.example.com/x).
    nonisolated static func site(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", var host = url.host?.lowercased(),
              !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// "a.b.example.com" → itself, "b.example.com", "example.com" (WebKit names a data record
    /// by its registrable domain, which is one of them).
    nonisolated static func suffixes(_ host: String) -> [String] {
        let labels = host.split(separator: ".")
        guard labels.count > 1 else { return [host] }
        return (0..<(labels.count - 1)).map { labels[$0...].joined(separator: ".") }
    }

    /// Does the data record named `name` belong to `host`?
    nonisolated static func record(_ name: String, matches host: String) -> Bool {
        let name = name.lowercased()
        return host == name || host.hasSuffix("." + name)
    }

    private static var cachedSalt: Data?

    /// 16 random bytes next to the hashes (the folder is kept out of backups: PredictFeature).
    private static var salt: Data {
        if let cachedSalt { return cachedSalt }
        var data = (try? Data(contentsOf: saltURL)).flatMap { $0.count == 16 ? $0 : nil }
        if data == nil {
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            data = Data(bytes)
            try? data?.write(to: saltURL, options: .atomic)
        }
        cachedSalt = data
        return data ?? Data()
    }

    static func hash(_ name: String) -> String { hash(name, salt: salt) }

    private static func hash(_ name: String, salt: Data) -> String {
        SHA256.hash(data: salt + Data(name.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Removing

    /// Sites the user has: open in a tab, held by a hidden page, or in History (checked by the caller).
    private static func inUse(_ name: String) -> Bool {
        let tabs = BrowserViewController.all.flatMap { $0.store.allTabs }.compactMap { $0.url.flatMap(site) }
        let hidden = Preloader.instance?.pages.compactMap { [$0.url, $0.host.webView?.url] }.flatMap { $0 }.compactMap { $0.flatMap(site) } ?? []
        return (tabs + hidden).contains { record(name, matches: $0) }
    }

    /// Removes the data of this run's noted sites now.
    static func removePending(_ done: (@MainActor () -> Void)? = nil) {
        cleanup?.cancel()
        cleanup = nil
        let hosts = pending
        pending = []
        guard !hosts.isEmpty else { done?(); return }
        remove(where: { name in hosts.contains { record(name, matches: $0) } }, keepFile: true, done)
    }

    /// "Forget What Kite Learned": every site noted, in this run or an earlier one (read before
    /// the folder is emptied).
    static func forget(_ done: (@MainActor () -> Void)? = nil) {
        cleanup?.cancel()
        cleanup = nil
        // This run's sites and the pages still hidden (the Preloader drops them right after).
        var hosts = pending
        for page in Preloader.instance?.pages ?? [] { hosts.formUnion([page.url, page.host.webView?.url].compactMap { $0.flatMap(site) }) }
        pending = []
        io.sync {}   // a note still being written
        let hashes = Set((try? String(contentsOf: fileURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
        let salt = (try? Data(contentsOf: saltURL)).flatMap { $0.count == 16 ? $0 : nil }
        cachedSalt = nil   // the folder is emptied next
        guard !hosts.isEmpty || (!hashes.isEmpty && salt != nil) else { done?(); return }
        remove(where: { name in
            if hosts.contains(where: { record(name, matches: $0) }) { return true }
            guard let salt else { return false }
            return hashes.contains(hash(name, salt: salt))
        }, keepFile: false, done)
    }

    /// Removes every data record `matches` names, except the sites the user has.
    /// `keepFile`: the noted hashes of what was handled leave the file (false: the folder is being emptied).
    private static func remove(where matches: @escaping (String) -> Bool, keepFile: Bool, _ done: (@MainActor () -> Void)?) {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let started = Date()
        store.fetchDataRecords(ofTypes: types) { records in
            let candidates = records.filter { matches($0.displayName) && !inUse($0.displayName) }
            let names = candidates.map(\.displayName)
            lastLookup = (records.count, names.count, Date().timeIntervalSince(started))
            let finish = {
                if keepFile { forgetHashes(of: names) }
                lastRemoval = (records.count, names.count, Date().timeIntervalSince(started))
                done?()
            }
            guard !candidates.isEmpty else { finish(); return }
            visited(names) { visited in
                let removable = candidates.filter { !visited.contains($0.displayName) }
                guard !removable.isEmpty else { finish(); return }
                store.removeData(ofTypes: types, for: removable) { finish() }
            }
        }
    }

    /// The last removal: records looked at, records matched, seconds until WebKit reported it
    /// done; and the same until the records were fetched and matched (tests, measurements).
    private(set) static var lastRemoval: (records: Int, matched: Int, seconds: TimeInterval)?
    private(set) static var lastLookup: (records: Int, matched: Int, seconds: TimeInterval)?

    /// The names (of `names`) the user has in History (a page on that site or under it).
    private static func visited(_ names: [String], _ done: @escaping @MainActor (Set<String>) -> Void) {
        var found: Set<String> = []
        var left = names.count
        for name in names {
            HistoryStore.shared.list(query: name, limit: 200) { rows in
                let hit = rows.contains { row in site(row.url).map { record(name, matches: $0) } ?? false }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if hit { found.insert(name) }
                        left -= 1
                        if left == 0 { done(found) }
                    }
                }
            }
        }
    }

    /// The noted hashes of `names` (removed, or kept because the user has them) leave the file.
    private static func forgetHashes(of names: [String]) {
        guard !names.isEmpty else { return }
        let gone = Set(names.map(hash))
        let file = fileURL
        io.async {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
            let lines = text.split(separator: "\n").map(String.init).filter { !gone.contains($0) }
            if lines.isEmpty { try? FileManager.default.removeItem(at: file) }
            else { try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8) }
        }
    }

    #if DEBUG
    static var pendingForTesting: Set<String> { pending }
    /// Tests: as after a relaunch (only the file knows the earlier run's sites).
    static func relaunchForTesting() { cleanup?.cancel(); cleanup = nil; pending = []; lastRemoval = nil; lastLookup = nil; io.sync {} }
    #endif
}
