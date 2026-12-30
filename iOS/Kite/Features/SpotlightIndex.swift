import CoreSpotlight
import CryptoKit
import UIKit
import UniformTypeIdentifiers

/// Spotlight: bookmarks and the Reading List are searchable from the Home Screen, as in
/// Safari (history and private tabs never are). Indexed well after launch, then again
/// when either changes (`DataSources.didChange`, coalesced; nothing is sent when the list
/// is the same), the items built off the main thread. A tapped result opens the page
/// (SceneDelegate, `url(for:)`).
@MainActor
enum SpotlightIndex {
    nonisolated static let bookmarksDomain = "bookmarks"
    nonisolated static let readingListDomain = "readingList"
    private static let digestKey = "kite.spotlightDigest"
    private static var pending: DispatchWorkItem?

    struct Entry: Hashable, Sendable {
        let id: String
        let domain: String
        let title: String
        let url: URL
    }

    static func install() {
        guard !BrowserData.isUnitTestRun else { return }
        NotificationCenter.default.addObserver(forName: DataSources.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { schedule(after: 3) }
        }
        schedule(after: 30)
    }

    private static func schedule(after delay: TimeInterval) {
        pending?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { update() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func entries() -> [Entry] {
        let bookmarks = BookmarkStore.shared.all().compactMap { node in
            node.url.map { Entry(id: "b:" + node.id.uuidString, domain: bookmarksDomain, title: node.title, url: $0) }
        }
        let reading = ReadingList.shared.items.map {
            Entry(id: "r:" + $0.id.uuidString, domain: readingListDomain, title: $0.title, url: $0.url)
        }
        return (bookmarks + reading).filter { $0.url.scheme == "http" || $0.url.scheme == "https" }
    }

    static func update() {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let entries = entries()
        let digest = digest(of: entries)
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: digestKey) != digest else { return }
        Task.detached(priority: .utility) {
            let items = entries.map(item)
            let index = CSSearchableIndex.default()
            try? await index.deleteSearchableItems(withDomainIdentifiers: [bookmarksDomain, readingListDomain])
            do {
                try await index.indexSearchableItems(items)
                await MainActor.run { defaults.set(digest, forKey: digestKey) }
            } catch {}
        }
    }

    /// The same list gives the same digest in every run (Swift's `Hasher` is seeded per
    /// process: with it every launch deleted and indexed everything again).
    nonisolated static func digest(of entries: [Entry]) -> String {
        var sha = SHA256()
        for entry in entries {
            sha.update(data: Data([entry.id, entry.domain, entry.title, entry.url.absoluteString].joined(separator: "\u{1F}").utf8))
            sha.update(data: Data([0x1E]))
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func item(_ entry: Entry) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .url)
        attributes.title = entry.title.isEmpty ? entry.url.host : entry.title
        attributes.contentDescription = entry.url.absoluteString
        attributes.url = entry.url
        attributes.domainIdentifier = entry.domain
        attributes.keywords = [entry.url.host].compactMap { $0 } + [entry.domain == bookmarksDomain ? "Bookmark" : "Reading List"]
        return CSSearchableItem(uniqueIdentifier: entry.id, domainIdentifier: entry.domain, attributeSet: attributes)
    }

    /// The page a tapped Spotlight result stands for.
    static func url(for activity: NSUserActivity) -> URL? {
        guard activity.activityType == CSSearchableItemActionType,
              let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return nil }
        let uuid = UUID(uuidString: String(id.dropFirst(2)))
        if id.hasPrefix("b:") { return BookmarkStore.shared.all().first { $0.id == uuid }?.url }
        if id.hasPrefix("r:") { return ReadingList.shared.items.first { $0.id == uuid }?.url }
        return nil
    }
}
