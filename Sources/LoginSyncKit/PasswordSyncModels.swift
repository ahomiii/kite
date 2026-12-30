import Foundation
import CryptoKit
import Security

// Saved passwords as they travel between devices (docs/login-sync.md, Passwords). They ride the
// login sync transport unchanged: `SitePayload` records whose `site` is a bucket name, `SyncEntry`
// values with change times and tombstones, in a zone of their own. A password only ever leaves a
// device inside a payload, and payloads only ever travel encrypted (CloudKit `encryptedValues`, or
// the test transport's sealed files). Nothing here is logged or written to disk in the clear.

/// One saved login with its password: the value of a login entry.
public struct PortableLogin: Codable, Equatable, Sendable {
    /// "https://host" or "https://host:port": lowercase, the scheme's default port left out
    /// (`SiteOrigin.string` on the Mac and on iOS, which agree).
    public var origin: String
    public var username: String
    public var password: String
    /// When the login was first saved, on the device that saved it (informational).
    public var created: Date?

    public init(origin: String, username: String, password: String, created: Date? = nil) {
        self.origin = origin
        self.username = username
        self.password = password
        self.created = created
    }

    enum CodingKeys: String, CodingKey { case origin = "o", username = "u", password = "p", created = "c" }

    public var key: String { PasswordSyncKey.login(origin: origin, username: username) }
    public var data: Data { SyncCodec.stable(self) }
    public static func decode(_ data: Data) -> PortableLogin? { try? JSONDecoder().decode(PortableLogin.self, from: data) }
}

/// A saved login without its password, as a device's store lists it.
public struct SavedLogin: Hashable, Sendable {
    public var origin: String
    public var username: String
    public var created: Date?
    /// When the store last wrote the item (the keychain's modification date).
    public var modified: Date?

    public init(origin: String, username: String, created: Date? = nil, modified: Date? = nil) {
        self.origin = origin
        self.username = username
        self.created = created
        self.modified = modified
    }

    public var key: String { PasswordSyncKey.login(origin: origin, username: username) }
    public static func == (a: SavedLogin, b: SavedLogin) -> Bool { a.key == b.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// The one portable identity of a login, the same on the Mac and on iOS: its origin (scheme, host,
/// port) and its exact username. Fields are separated by U+001F, which neither contains.
public enum PasswordSyncKey {
    static let separator: Character = "\u{1F}"

    public enum Kind: Sendable { case login(origin: String, username: String), never(origin: String) }

    public static func login(origin: String, username: String) -> String { "p\(separator)\(origin)\(separator)\(username)" }
    public static func never(origin: String) -> String { "n\(separator)\(origin)" }

    public static func parse(_ key: String) -> Kind? {
        let parts = key.split(separator: separator, maxSplits: 2, omittingEmptySubsequences: false)
        switch parts.first {
        case "p"? where parts.count == 3 && !parts[1].isEmpty: return .login(origin: String(parts[1]), username: String(parts[2]))
        case "n"? where parts.count == 2 && !parts[1].isEmpty: return .never(origin: String(parts[1]))
        default: return nil
        }
    }

    /// The record that holds the "never save" sites.
    public static let neverBucket = "#never"

    /// Longest password and key (origin and username) that sync, in UTF-8 bytes. A longer one
    /// stays on its device: one huge value would make its whole record too large to send.
    public static let maxPasswordBytes = 4096
    public static let maxKeyBytes = 2048

    public static func isSyncable(key: String, password: String) -> Bool {
        password.utf8.count <= maxPasswordBytes && key.utf8.count <= maxKeyBytes
    }

    /// The record a login belongs to: one of 256, from an unsalted hash of its key, so every
    /// device puts the same login in the same record. Bucket names say nothing about the login
    /// (they are kept on disk by the transport). A change re-sends only its bucket.
    public static func bucket(for key: String) -> String {
        if case .never? = parse(key) { return neverBucket }
        let byte = Array(SHA256.hash(data: Data(key.utf8)))[0]
        return String(format: "pw-%02x", byte)
    }
}

/// What a device recorded about one login or "never save" site, without the key or the value:
/// the state file is keyed by a keyed digest of the login's key.
struct PasswordBaseline: Codable, Equatable, Sendable {
    /// Keyed digest of the password ("1" for a "never save" site); nil: deleted (a tombstone).
    var digest: String?
    /// The change time that syncs (last write wins).
    var modified: Date
    /// When this device last knew what its store holds for the login: a store modification date up
    /// to this time is no change (the keychain stamps a write a moment before it is recorded).
    var seen: Date?
    var bucket: String
    /// This device's version is not on the server yet.
    var pending: Bool
    /// Recorded with the previous key (before it moved out of the state file): 2, the entry's own
    /// digest and its value's; 1, its value's only. Moved over when the login is next seen.
    var legacy: Int?

    init(digest: String?, modified: Date, seen: Date?, bucket: String, pending: Bool, legacy: Int? = nil) {
        self.digest = digest
        self.modified = modified
        self.seen = seen
        self.bucket = bucket
        self.pending = pending
        self.legacy = legacy
    }

    enum CodingKeys: String, CodingKey { case digest = "d", modified = "m", seen = "s", bucket = "b", pending = "p", legacy = "o" }

    var isTombstone: Bool { digest == nil }
}

struct PasswordSyncStateFile: Codable, Equatable {
    /// The digests' key. Only in files written before it moved to the keychain
    /// (`PasswordSyncSaltStore`), and in test runs without a salt store.
    var salt: Data?
    /// Keyed digest of a login's key → what this device knows of it.
    var entries: [String: PasswordBaseline] = [:]
    /// Buckets with changes to send.
    var dirty: Set<String> = []
    /// The first look at the store and the first fetch are done.
    var joined = false
    var lastSync: Date?
    /// Sync was turned off because the synced data was removed from iCloud (on any device).
    var removedRemotely = false
    /// Buckets with another device's change that couldn't be written here: fetched again and
    /// merged at the next launch or fetch (bucket names say nothing about the logins).
    var unapplied: Set<String> = []

    init(salt: Data? = nil) { self.salt = salt }

    enum CodingKeys: String, CodingKey { case salt, entries, dirty, joined, lastSync, removedRemotely, unapplied }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        salt = try c.decodeIfPresent(Data.self, forKey: .salt)
        entries = try c.decodeIfPresent([String: PasswordBaseline].self, forKey: .entries) ?? [:]
        dirty = try c.decodeIfPresent(Set<String>.self, forKey: .dirty) ?? []
        joined = try c.decodeIfPresent(Bool.self, forKey: .joined) ?? false
        lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
        removedRemotely = try c.decodeIfPresent(Bool.self, forKey: .removedRemotely) ?? false
        unapplied = try c.decodeIfPresent(Set<String>.self, forKey: .unapplied) ?? []
    }

    static func newSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    /// Digest of a login's key: keyed with this device's secret salt, so the file can't be
    /// matched against guessed sites or usernames.
    static func keyDigest(_ key: String, salt: Data) -> String { SyncDigest.salted(Data(("k\u{1F}" + key).utf8), salt: salt) }
    static func valueDigest(_ password: String, salt: Data) -> String { SyncDigest.salted(Data(("v\u{1F}" + password).utf8), salt: salt) }
}

/// Written whole, and only when it changed: passwords change seldom. Never in backups: restored on
/// another device the file would be useless (its key stays in this device's keychain).
extension PasswordSyncStateFile: StoredState {
    struct Change: Codable, Sendable {}
    func change(since old: PasswordSyncStateFile) -> StateChange<Change> {
        var old = old
        old.lastSync = lastSync   // not worth a write alone
        return self == old ? .none : .all
    }
    mutating func apply(_ change: Change) {}
}

/// Where the key of the state file's digests is kept, apart from the file: whoever can read the
/// file (a backup, another process of the user) can then test neither password guesses against
/// its digests nor whether two logins share a password.
@MainActor
public protocol PasswordSyncSaltStore: AnyObject {
    func salt(named name: String) -> Data?
    /// nil removes it. Returns whether it was stored.
    @discardableResult func setSalt(_ salt: Data?, named name: String) -> Bool
}

/// Tests: salts in memory.
@MainActor
public final class MemorySaltStore: PasswordSyncSaltStore {
    public private(set) var salts: [String: Data] = [:]
    public init() {}
    public func salt(named name: String) -> Data? { salts[name] }
    @discardableResult public func setSalt(_ salt: Data?, named name: String) -> Bool { salts[name] = salt; return true }
}

/// The app's: a generic password in the keychain, this device only (never in iCloud Keychain or
/// a backup), readable after the first unlock without any prompt (a push may wake the app while
/// the device is locked), no biometric access control. On the Mac it lives in the data
/// protection keychain, which needs the app's signed entitlements: without them `setSalt`
/// fails and the engine keeps the old behaviour (the salt in the state file).
@MainActor
public final class KeychainSaltStore: PasswordSyncSaltStore {
    let service: String
    let accessGroup: String?

    public init(service: String = "com.arturberkovics.kite.password-sync", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func query(_ name: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: name,
                                    kSecAttrSynchronizable as String: false]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public func salt(named name: String) -> Data? {
        var query = query(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data, data.count >= 16 else { return nil }
        return data
    }

    @discardableResult
    public func setSalt(_ salt: Data?, named name: String) -> Bool {
        guard let salt else {
            let status = SecItemDelete(query(name) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let status = SecItemUpdate(query(name) as CFDictionary, [kSecValueData as String: salt] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query(name)
        item[kSecValueData as String] = salt
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Kite password sync"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
