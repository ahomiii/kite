import Foundation

/// Where payloads go: CloudKit's private database (`CloudKitTransport`), or a shared folder in
/// tests (`FolderTransport`). A transport keeps its own bookkeeping (record names, change tags)
/// and asks the engine for a site's payload when it sends; it hands what it fetched to the engine.
@MainActor
public protocol LoginSyncTransport: AnyObject {
    var delegate: LoginSyncTransportDelegate? { get set }
    /// Starts (or resumes) syncing: subscriptions, saved state. Returns once ready to fetch.
    func start() async
    func stop()
    /// Fetches what other devices changed; their payloads reach `delegate.transport(_:received:)` before it returns.
    /// Returns whether the fetch got through to the end (false: not connected, or an error).
    @discardableResult func fetchChanges() async -> Bool
    /// Fetches these sites' records again, whether or not they changed, and hands them to
    /// `delegate.transport(_:received:)` (a change that couldn't be written here, after a relaunch).
    /// Returns whether every known record could be read.
    @discardableResult func refetch(sites: Set<String>) async -> Bool
    /// The engine no longer holds these sites' server copies: they are fetched again before they
    /// are next sent (a save replaces the whole record).
    func invalidate(sites: Set<String>)
    /// These sites have changes to send.
    func markChanged(_ sites: Set<String>)
    /// Sends what is marked; asks `delegate.transport(_:payloadFor:)` for each site.
    func sendChanges() async
    /// Removes a site's record (a site added to the "don't sync" list).
    func delete(site: String)
    /// Deletes everything synced (the whole zone).
    func deleteAll() async throws
    /// Forgets local bookkeeping (after the data was removed, or the account changed).
    func reset()
    /// Returns once its bookkeeping is on the disk.
    func flushToDisk()
}

extension LoginSyncTransport {
    public func flushToDisk() {}
}

@MainActor
public protocol LoginSyncTransportDelegate: AnyObject {
    /// The current payload of a site, to send. nil: nothing to send (the site's record is left as it is).
    func transport(_ transport: LoginSyncTransport, payloadFor site: String) async -> SitePayload?
    /// These payloads are on the server now.
    func transport(_ transport: LoginSyncTransport, didSave payloads: [SitePayload])
    /// A marked site had nothing new to send.
    func transport(_ transport: LoginSyncTransport, nothingToSendFor site: String)
    /// Payloads other devices sent (also the server's copy after a conflict).
    func transport(_ transport: LoginSyncTransport, received payloads: [SitePayload]) async
    /// The synced data was deleted from the server (Remove synced data, on any device).
    func transportRemoteDataWasDeleted(_ transport: LoginSyncTransport)
    /// End-to-end encryption keys were reset on the account: everything must be sent again.
    func transportNeedsFullResend(_ transport: LoginSyncTransport)
    /// Another iCloud account, which the user chose to sync with: what was recorded belongs to the old one.
    func transportStartsOver(_ transport: LoginSyncTransport)
    func transport(_ transport: LoginSyncTransport, statusChanged status: LoginSyncStatus)
    /// The transport is about to record what it fetched or sent. The delegate's own state goes to the
    /// disk first (its turn on the writing queue is earlier), and the transport writes nothing if
    /// that failed: a change token ahead of the state would skip changes that were never recorded.
    func transportWillSaveState(_ transport: LoginSyncTransport) -> @Sendable () -> Bool
}

/// What Settings shows.
public enum LoginSyncStatus: Equatable, Sendable {
    case off
    /// This build can't sync (not signed for iCloud, or a test run).
    case unavailable(String)
    case starting
    case syncing
    case synced(Date)
    case noAccount
    /// iCloud's end-to-end encryption (iCloud Keychain) isn't available: nothing is sent.
    case encryptionUnavailable
    case accountChanged
    case removedRemotely
    case storageFull
    case error(String)

    /// The line under the switch in Settings.
    public func text(now: Date = Date()) -> String {
        switch self {
        case .off: return "Off"
        case .unavailable(let why): return why
        case .starting: return "Connecting to iCloud…"
        case .syncing: return "Syncing…"
        case .synced(let date):
            let seconds = max(0, now.timeIntervalSince(date))
            if seconds < 60 { return "Synced just now" }
            if seconds < 3600 { let m = Int(seconds / 60); return "Synced \(m) min ago" }
            if seconds < 86_400 { let h = Int(seconds / 3600); return "Synced \(h) hour\(h == 1 ? "" : "s") ago" }
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return "Synced \(formatter.string(from: date))"
        case .noAccount: return "iCloud not signed in"
        case .encryptionUnavailable: return "iCloud Keychain off: end-to-end encryption unavailable, nothing is synced"
        case .accountChanged: return "The iCloud account changed: turn sync on again to use it with this account"
        case .removedRemotely: return "Synced data was removed from iCloud: turn sync on again to start over"
        case .storageFull: return "iCloud storage is full: changes wait until there is space"
        case .error(let message): return "Not synced: \(message)"
        }
    }

    /// Whether sync is paused for a reason the user must act on.
    public var blocksSync: Bool {
        switch self {
        case .noAccount, .encryptionUnavailable, .accountChanged, .removedRemotely, .unavailable: return true
        default: return false
        }
    }
}
