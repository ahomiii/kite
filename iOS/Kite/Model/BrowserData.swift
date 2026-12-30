import UIKit
import WebKit

/// The browser's own data (history, bookmarks, reading list, favicons, suggestions):
/// where it lives on disk, and how it is wired into the rest of the app
/// (`DataSources`, `Panels.showLibrary`, `WebHooks.didFinish`, the page menu).
///
/// Launch cost on the main thread: the plist stores' first access if the start page asks
/// before they are warmed (a few KB). History (SQLite) only ever runs on its own serial
/// queue (opened there as launch starts, so the start page's Frequently Visited is read by
/// the time it asks); the plist stores decode on a background queue after the first frame.
enum BrowserData {
    /// Application Support (a throwaway folder for UI-test runs of debug builds).
    static let directory: URL = {
        let url: URL
        if isUITestRun {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("KiteUITest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Caches (favicons: the system may purge them, they come back on the next visit).
    static let cachesDirectory: URL = {
        let base = isUITestRun ? directory : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base
    }()

    /// `-KiteUITestData YES` (debug builds): empty stores in a temporary folder, seeded
    /// with sample data, and an in-memory password store.
    static let isUITestRun: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "KiteUITestData")
        #else
        return false
        #endif
    }()

    /// Unit tests run inside the app (TEST_HOST): stores must not touch the real files.
    static let isUnitTestRun = NSClassFromString("XCTestCase") != nil && !isUITestRun

    // MARK: Change notification

    private static var changePosted = false

    /// Coalesces a burst of changes into one `DataSources.didChange`.
    @MainActor
    static func changed() {
        guard !changePosted else { return }
        changePosted = true
        DispatchQueue.main.async {
            changePosted = false
            NotificationCenter.default.post(name: DataSources.didChange, object: nil)
        }
    }

    // MARK: Install

    @MainActor
    static func install() {
        DataSources.suggestions = { text, store, completion in
            AddressBarPrediction.query(text, store: store, completion: completion)
        }
        SuggestionEngine.installWarmUp()
        DataSources.favorites = {
            BookmarkStore.shared.favorites.children?.compactMap { node in
                node.url.map { SiteItem(title: node.title, url: $0, date: node.added) }
            } ?? []
        }
        DataSources.frequentlyVisited = {
            let favorites = Set(BookmarkStore.shared.favorites.children?.compactMap { $0.url.map(BookmarkStore.key) } ?? [])
            return HistoryStore.shared.cachedTopSites().filter { !favorites.contains(BookmarkStore.key($0.url)) }
                .prefix(8).map { SiteItem(title: $0.title, url: $0.url, date: $0.lastVisit) }
        }
        DataSources.readingList = {
            ReadingList.shared.sortedItems.map { SiteItem(title: $0.title, url: $0.url, date: $0.added) }
        }
        DataSources.isBookmarked = { BookmarkStore.shared.isBookmarked($0) }
        DataSources.addBookmark = { title, url, favorite in
            let store = BookmarkStore.shared
            store.add(url: url, title: title, to: favorite ? store.favorites : store.root)
        }
        DataSources.addToReadingList = { title, url in ReadingList.shared.add(url: url, title: title) }
        DataSources.favicon = { url, completion in FaviconStore.shared.icon(for: url, completion: completion) }
        Panels.showLibrary = { browser in LibraryViewController.present(in: browser) }

        WebHooks.shared.didFinish.append { tab in
            guard let url = tab.url, !isFailedLoad(tab) else { return }
            if tab.isPrivate {
                // Private tabs: an icon already cached is shown, nothing is fetched or recorded.
                if let icon = FaviconStore.shared.cachedIcon(for: url) { tab.favicon = icon }
                return
            }
            HistoryStore.shared.recordVisit(url: url, title: tab.title)
            FaviconStore.shared.load(for: tab)
        }
        LibraryPageMenu.register()

        // The start page asks for Frequently Visited before the first frame: its read starts
        // now, on the history queue. The small stores are warmed off the main thread once
        // launch is over, so the start page and the library never wait for a file read.
        HistoryStore.shared.warmTopSites()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            BookmarkStore.shared.preload()
            ReadingList.shared.preload()
            HistoryStore.shared.refreshTopSites()
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { FaviconStore.shared.trimMemory() }
        }
        #if DEBUG
        DataUITestHooks.start()
        #endif
    }

    /// The page that finished is Kite's error page for a load that failed ("Can't Connect",
    /// a certificate warning): not a visit, for history or Frequently Visited.
    @MainActor
    static func isFailedLoad(_ tab: Tab) -> Bool {
        guard let state = tab.features.errorPage else { return false }
        return state.url == tab.url || state.url == tab.webView?.url
    }
}

/// A Codable value in one binary plist: read lazily (background preload, or a
/// synchronous read on first access), written off the main thread, coalesced.
final class PlistFile<Value: Codable>: @unchecked Sendable {
    let url: URL?
    private let queue: DispatchQueue
    private var preloaded: Value?
    private var readFailed = false

    init(url: URL?, label: String) {
        self.url = url
        queue = DispatchQueue(label: label, qos: .utility)
    }

    /// Decodes the file on the background queue; `read()` then returns it without I/O.
    func preload() {
        guard let url else { return }
        queue.async {
            if self.preloaded == nil { self.preloaded = self.decode(url) }
        }
    }

    /// The stored value (nil: no file yet, or unreadable).
    func read() -> Value? {
        guard let url else { return nil }
        return queue.sync { preloaded ?? decode(url) }
    }

    private func decode(_ url: URL) -> Value? {
        do {
            let data = try Data(contentsOf: url)
            readFailed = false
            do { return try PropertyListDecoder().decode(Value.self, from: data) }
            catch {
                // Preserve damaged bytes before allowing a fresh store.
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("damaged-" + UUID().uuidString))
                return nil
            }
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch { readFailed = true; return nil }
    }

    /// Encodes now (the caller's copy of the value) and writes on the queue.
    func write(_ value: Value) {
        guard let url else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(value) else { return }
        queue.async {
            guard !self.readFailed else { return }
            self.preloaded = nil
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Waits for queued writes (tests).
    func flush() { queue.sync {} }
}

/// Debounces a store's writes: many edits in a row are one file write.
@MainActor
final class SaveScheduler {
    private var pending: DispatchWorkItem?
    private let delay: TimeInterval
    private let save: () -> Void

    init(delay: TimeInterval = 0.5, save: @escaping () -> Void) {
        self.delay = delay
        self.save = save
        AppLifecycle.shared.onDidEnterBackground { [weak self] in self?.flush() }
    }

    func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flush() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Saves now if a save is waiting.
    func flush() {
        guard let work = pending else { return }
        work.cancel()
        pending = nil
        save()
    }
}

/// How lists show a URL: without scheme, "www." and credentials ("apple.com/iphone").
enum URLText {
    static func display(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.user = nil
        components.password = nil
        let scheme = components.scheme?.lowercased()
        guard scheme == "http" || scheme == "https", var host = components.host, !host.isEmpty else {
            return components.string ?? url.absoluteString
        }
        host = host.lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if let port = components.port { host += ":\(port)" }
        var text = host + components.percentEncodedPath
        if let query = components.percentEncodedQuery { text += "?" + query }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// The host as shown under a title ("apple.com").
    static func host(_ url: URL) -> String {
        guard let host = url.host?.lowercased() else { return url.absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
