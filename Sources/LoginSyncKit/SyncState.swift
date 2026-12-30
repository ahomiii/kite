import Foundation

/// What this device knows about every synced entry, without the values: a salted digest
/// (HMAC with a random per-device key), the time it last changed, a cookie's expiry, and flags.
/// That is enough to tell what changed here since the last look, which side of a conflict is
/// newer, and whether a disappearance was a sign-out, an expiry or a local clean-up.
/// Kept in a `StateFile` (mode 0600) beside the profile's other files.
struct BaselineEntry: Codable, Equatable, Sendable {
    /// nil: deleted (a tombstone).
    var digest: String?
    var modified: Date
    /// A cookie's expiry (seconds since 1970); nil for session cookies and storage items.
    var expires: Double?
    var flags: Flags = []
    /// Digest of the synced version this came from, when the store holds it slightly differently
    /// (WebKit adjusts some attributes): that version is no news then.
    var source: String?

    struct Flags: OptionSet, Codable, Equatable, Sendable {
        let rawValue: UInt8
        /// Deleted on this device only (Delete browsing data, Remove site data): newer than any
        /// older value from another device, but never sent.
        static let localOnly = Flags(rawValue: 1)
        /// Another device's value this device's store refused (WebKit rejected the cookie):
        /// not here, and its absence is no deletion.
        static let phantom = Flags(rawValue: 2)
        /// New here and not in iCloud yet when this device last looked: what a site gives a first-time
        /// visitor. It loses to a value another device already synced.
        static let fresh = Flags(rawValue: 4)
    }

    enum CodingKeys: String, CodingKey { case digest = "d", modified = "m", expires = "x", flags = "f", source = "s" }

    var isTombstone: Bool { digest == nil }
}

struct SyncStateFile: Codable, Equatable {
    var salt: Data
    /// site → entry key → baseline.
    var sites: [String: [String: BaselineEntry]] = [:]
    /// Sites with changes to send.
    var dirty: Set<String> = []
    /// The first fetch and local scan are done: entries found from now on are new changes,
    /// before that they are what the device had (older than anything another device sent).
    var joined = false
    /// Sites where another device's sign-in didn't hold here (the site signed this device
    /// out right after it was applied): site → when. They aren't synced on this device.
    var rejected: [String: Date] = [:]
    /// site → when the user last signed in there, on any device.
    var signedIn: [String: Date] = [:]
    /// Sites that kept another device's sign-in on this device (no trial any more).
    var accepted: Set<String> = []
    var lastSync: Date?
    /// Sync was turned off because the synced data was removed from iCloud (on any device).
    var removedRemotely = false

    static func fresh() -> SyncStateFile {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return SyncStateFile(salt: Data(bytes))
    }
}

/// What the state file's log holds: the entries that changed, and the small rest when it did.
extension SyncStateFile: StoredState {
    struct Change: Codable, Sendable {
        var sites: [String: DictionaryChange<BaselineEntry>] = [:]
        var removedSites: [String] = []
        /// Everything but the sites.
        var rest: SyncStateFile?
    }

    func change(since old: SyncStateFile) -> StateChange<Change> {
        guard salt == old.salt else { return .all }
        var change = Change()
        if sites != old.sites {
            for (site, entries) in sites {
                let part = DictionaryChange(from: old.sites[site] ?? [:], to: entries)
                if !part.isEmpty { change.sites[site] = part }
            }
            change.removedSites = old.sites.keys.filter { sites[$0] == nil }
        }
        // The time of the last sync alone isn't worth a write: it goes along with the next one
        // (only Settings shows it).
        var rest = self, before = old
        (rest.sites, before.sites, before.lastSync) = ([:], [:], rest.lastSync)
        if rest != before { change.rest = rest }
        guard !change.sites.isEmpty || !change.removedSites.isEmpty || change.rest != nil else { return .none }
        change.rest = rest
        return .part(change)
    }

    mutating func apply(_ change: Change) {
        for site in change.removedSites { sites[site] = nil }
        for (site, part) in change.sites { part.apply(to: &sites[site, default: [:]]) }
        if var rest = change.rest {
            rest.sites = sites
            self = rest
        }
    }
}
