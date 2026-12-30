import Foundation
import Security
@preconcurrency import LocalAuthentication
import WebKit
import CryptoKit
import PublicSuffixList

/// scheme://host[:port] of a page or frame. `port` is 0 for the scheme's default.
struct SiteOrigin: Hashable {
    let scheme: String
    let host: String
    let port: Int

    init?(scheme: String, host: String, port: Int) {
        let scheme = scheme.lowercased(), host = host.lowercased()
        guard scheme == "https" || scheme == "http", !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? 0 : max(port, 0)
    }

    /// Trusted origin of a frame, as WebKit reports it (never what the page claims).
    init?(_ origin: WKSecurityOrigin) { self.init(scheme: origin.protocol, host: origin.host, port: origin.port) }

    /// Trusted origin of a frame in either engine (PageMessage: what the engine reports).
    init?(_ origin: PageOrigin?) {
        guard let origin else { return nil }
        self.init(scheme: origin.scheme, host: origin.host, port: origin.port)
    }

    init?(url: URL?) {
        guard let url, let scheme = url.scheme, let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: url.port ?? 0)
    }

    /// Parses "https://site/..." and bare "site.com/..." (assumed https).
    init?(string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let url = URL(string: text.contains("://") ? text : "https://" + text)
        self.init(url: url)
    }

    var string: String { "\(scheme)://\(host)" + (port == 0 ? "" : ":\(port)") }
    /// Host without "www." (and with a non-default port), for display and matching.
    var bareHost: String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    var display: String { bareHost + (port == 0 ? "" : ":\(port)") }
    /// https, or a loopback host (browsers treat those as secure contexts).
    var isSecure: Bool { scheme == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) }
    /// Registrable domain ("eTLD+1") by the Public Suffix List, private suffixes
    /// included: `alice.github.io` and `evil.github.io` are different sites.
    var site: String { Self.registrable(bareHost) }

    static func registrable(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        // IPs, localhost and single labels are their own site.
        if !host.contains(".") || host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        // Without the list (a bare `swift build` binary has no Resources/Blocker/psl),
        // every host is its own site: logins are then only offered on their exact host.
        guard pslAvailable else { return host }
        return PublicSuffixList.effectiveTLDPlusOne(host) ?? host
    }

    /// swift-psl `fatalError`s when its data files are missing: check once.
    private static let pslAvailable: Bool = {
        let folder = PublicSuffixList.resourceDirectory
            ?? Bundle.main.resourceURL?.appendingPathComponent("Blocker/psl", isDirectory: true)
        guard let folder else { return false }
        return ["common", "negated", "asterisk"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0 + ".bin").path)
        }
    }()

    /// Whether a login saved for `self` may be offered on `page`: same host (ignoring
    /// "www."), same port, same scheme (an http login may be used on https, not back).
    func exactlyMatches(_ page: SiteOrigin) -> Bool {
        bareHost == page.bareHost && port == page.port && (scheme == page.scheme || (scheme == "http" && page.scheme == "https"))
    }

    /// Same registrable domain but another host (Chrome's "public suffix" matches):
    /// offered in the dropdown with its host shown, never filled automatically.
    func isRelated(to page: SiteOrigin) -> Bool {
        !exactlyMatches(page) && site == page.site && port == page.port
            && (scheme == page.scheme || (scheme == "http" && page.scheme == "https"))
    }
}

/// One saved login, without its password (which only lives in the keychain).
struct Login: Hashable {
    let origin: SiteOrigin
    let username: String
    var created: Date?
    var modified: Date?

    var id: String { origin.string + "\n" + username }
    static func == (a: Login, b: Login) -> Bool { a.origin == b.origin && a.username == b.username }
    func hash(into hasher: inout Hasher) { hasher.combine(origin); hasher.combine(username) }

    init(origin: SiteOrigin, username: String, created: Date? = nil, modified: Date? = nil) {
        self.origin = origin
        self.username = username
        self.created = created
        self.modified = modified
    }

    init?(id: String) {
        guard let cut = id.firstIndex(of: "\n"), let origin = SiteOrigin(string: String(id[..<cut])) else { return nil }
        self.init(origin: origin, username: String(id[id.index(after: cut)...]))
    }
}

/// Where secrets are kept. Calls run on the store's background queue.
protocol CredentialBackend: AnyObject, Sendable {
    func list() -> [Login]
    func read(_ login: Login, context: LAContext?) -> String?
    func addIfMissing(_ login: Login, password: String, context: LAContext?) -> Bool
    /// Adds the login or replaces its password.
    func write(_ login: Login, password: String, context: LAContext?) -> Bool
    func delete(_ login: Login, context: LAContext?) -> Bool
    /// Another device's password (password sync): written without ever asking the user.
    func writeSynced(_ login: Login, password: String) -> Bool
}

extension CredentialBackend {
    func writeSynced(_ login: Login, password: String) -> Bool { write(login, password: password, context: nil) }
}

/// A normal file-keychain read never opens an ACL dialog. Remember refusals so
/// the password manager can offer a user-initiated retry for just those items.
struct LegacyLoginAccess {
    private(set) var blocked = Set<Login>()

    mutating func record(_ status: OSStatus, for login: Login) {
        switch status {
        case errSecInteractionNotAllowed, errSecAuthFailed: blocked.insert(login)
        case errSecSuccess, errSecItemNotFound: blocked.remove(login)
        default: break
        }
    }

    /// The system's Always Allow button records the trust decision in the ACL.
    /// A one-time approval releases the secret once and fails the subsequent silent read.
    func unlock(confirm: (Login) -> Bool, canReadSilently: (Login) -> Bool) -> Int {
        var count = 0
        for login in blocked.sorted(by: { $0.id < $1.id }) {
            if canReadSilently(login) { count += 1; continue }
            guard confirm(login), canReadSilently(login) else { break }
            count += 1
        }
        return count
    }
}

/// Release builds with a provisioned, app-specific group store items in Kite's own
/// data-protection keychain access group (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
/// isolated to Kite's signed team + bundle group, no per-item biometric ACL). Only the
/// explicit copy operation may ask for access to an older file-keychain item.
final class KeychainBackend: CredentialBackend, @unchecked Sendable {
    let accessGroup: String?
    /// Tells Kite's kinds of items apart: passwords ('Kite'), payment cards (AutofillStore).
    private let creator: FourCharCode
    private let label: String?
    private(set) var legacyAccess = LegacyLoginAccess()
    private let allowLegacyPrompt: Bool

    init(accessGroup: String?, allowLegacyPrompt: Bool = false, creator: FourCharCode = 0x4B69_7465, label: String? = nil) {
        self.accessGroup = accessGroup
        self.creator = creator
        self.label = label
        self.allowLegacyPrompt = allowLegacyPrompt
    }

    static var signedAccessGroup: String? {
        #if DEBUG
        return nil
        #else
        guard let task = SecTaskCreateFromSelf(nil),
              let identifier = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String,
              identifier.hasSuffix("." + (Bundle.main.bundleIdentifier ?? "com.arturberkovics.kite")),
              let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String],
              groups.contains(identifier) else { return nil }
        return identifier
        #endif
    }

    /// Every data-protection keychain call carries an `LAContext`: silent (`interactionNotAllowed`)
    /// unless the caller explicitly passed an authenticated context. That guarantees macOS can never
    /// pop up an unprompted system Touch ID sheet on launch, reload, save, or background sync.
    private func scope(_ query: [String: Any], context: LAContext? = nil, attributesOnly: Bool = false) -> [String: Any] {
        var query = query
        query[kSecUseDataProtectionKeychain as String] = accessGroup != nil
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            let auth = context ?? LAContext()
            if context == nil { auth.interactionNotAllowed = true }
            query[kSecUseAuthenticationContext as String] = auth
        }
        return query
    }

    // The file-based Keychain uses its own interaction control. Keep the existing
    // setting and restore it on every exit. All accesses here use the store's serial queue.
    private func access<T>(_ action: () -> T, failure: T) -> T {
        guard accessGroup == nil && !allowLegacyPrompt else { return action() }
        var original: DarwinBoolean = false
        guard SecKeychainGetUserInteractionAllowed(&original) == errSecSuccess else { return failure }
        guard original.boolValue else { return action() }
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return failure }
        defer { SecKeychainSetUserInteractionAllowed(original.boolValue) }
        return action()
    }

    private func query(_ login: Login) -> [String: Any] {
        [kSecClass as String: kSecClassInternetPassword,
         kSecAttrServer as String: login.origin.host,
         kSecAttrProtocol as String: login.origin.scheme == "https" ? kSecAttrProtocolHTTPS : kSecAttrProtocolHTTP,
         kSecAttrPort as String: login.origin.port,
         kSecAttrAccount as String: login.username,
         kSecAttrCreator as String: creator]
    }

    func list() -> [Login] { listResult() ?? [] }

    func listResult() -> [Login]? { listWithStatus().1 }

    func listWithStatus(context: LAContext? = nil) -> (OSStatus, [Login]?) {
        let query: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
                                    kSecAttrCreator as String: creator,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        let status = access({ SecItemCopyMatching(scope(query, context: context, attributesOnly: true) as CFDictionary, &result) }, failure: errSecInteractionNotAllowed)
        if status == errSecItemNotFound { return (errSecSuccess, []) }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return (status, nil) }
        let logins: [Login] = items.compactMap { item in
            let proto = item[kSecAttrProtocol as String] as? String
            let scheme = proto == (kSecAttrProtocolHTTP as String) ? "http" : "https"
            guard let host = item[kSecAttrServer as String] as? String,
                  let origin = SiteOrigin(scheme: scheme, host: host, port: item[kSecAttrPort as String] as? Int ?? 0)
            else { return nil }
            return Login(origin: origin, username: item[kSecAttrAccount as String] as? String ?? "",
                         created: item[kSecAttrCreationDate as String] as? Date,
                         modified: item[kSecAttrModificationDate as String] as? Date)
        }
        return (errSecSuccess, logins)
    }

    func read(_ login: Login, context: LAContext?) -> String? {
        let (status, data) = readData(login, context: context)
        guard status == errSecSuccess, let data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func readData(_ login: Login, context: LAContext?) -> (OSStatus, Data?) {
        var query = query(login)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = access({ SecItemCopyMatching(scope(query, context: context) as CFDictionary, &result) }, failure: errSecInteractionNotAllowed)
        if accessGroup == nil && !allowLegacyPrompt { legacyAccess.record(status, for: login) }
        return (status, result as? Data)
    }

    func write(_ login: Login, password: String, context: LAContext?) -> Bool {
        // A file-keychain item another build of Kite owns accepts a new secret from us
        // (its "encrypt" right is open), but afterwards no app can read it, and we can't
        // delete it either. Never touch one we can't read.
        if accessGroup == nil && !allowLegacyPrompt,
           [errSecInteractionNotAllowed, errSecAuthFailed].contains(readData(login, context: nil).0) { return false }
        let data = Data(password.utf8)
        let status = access({ SecItemUpdate(scope(query(login), context: context) as CFDictionary, [kSecValueData as String: data] as CFDictionary) }, failure: errSecInteractionNotAllowed)
        if status == errSecSuccess { return true }
        if accessGroup != nil, status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            return replaceProtected(login, password: password, deleteContext: context)
        }
        guard status == errSecItemNotFound else { return false }
        return addIfMissing(login, password: password, context: context)
    }

    func addIfMissing(_ login: Login, password: String, context: LAContext?) -> Bool {
        add(query(login), login, password: password, context: context)
    }

    /// Adds an item with Kite's protection: app-isolated data-protection keychain group,
    /// this device only, while unlocked (no per-item biometric ACL, so launch/autofill/save/sync never prompt).
    private func add(_ base: [String: Any], _ login: Login, password: String, context: LAContext?) -> Bool {
        var item = base
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrLabel as String] = label ?? login.origin.display
        item[kSecAttrDescription as String] = label ?? "Kite web form password"
        item[kSecAttrAuthenticationType as String] = kSecAttrAuthenticationTypeHTMLForm
        if accessGroup != nil {
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        return access({ SecItemAdd(scope(item, context: context) as CFDictionary, nil) }, failure: errSecInteractionNotAllowed) == errSecSuccess
    }

    /// One-time migration for items saved by older Kite versions (0.1.5–0.1.12) with a `.biometryAny`
    /// ACL: reads each item that cannot be read silently using the caller's authenticated `context`,
    /// and crash-safely replaces it with a non-biometric `WhenUnlockedThisDeviceOnly` item.
    @discardableResult
    func migrateFromBiometricACL(context: LAContext) -> Int {
        guard accessGroup != nil else { return 0 }
        let (status, logins) = listWithStatus(context: context)
        guard status == errSecSuccess, let logins else { return 0 }
        var migrated = 0
        for login in logins {
            // Already readable silently: no biometric ACL to strip.
            if readData(login, context: nil).0 == errSecSuccess { continue }
            guard let secret = read(login, context: context) else { continue }
            if replaceProtected(login, password: secret, deleteContext: context) { migrated += 1 }
        }
        return migrated
    }

    func delete(_ login: Login, context: LAContext?) -> Bool {
        let status = access({ SecItemDelete(scope(query(login), context: context) as CFDictionary) }, failure: errSecInteractionNotAllowed)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Another device's password (password sync), written without Touch ID. `scope` gives every
    /// call here a context that may not interact, so nothing can prompt. The biometric access
    /// control guards reading a secret; adding an item and deleting one need no authentication.
    /// Replacing a protected secret may, so when the update is refused the new value is added
    /// first, under a name no listing shows, and only then is the old item deleted
    /// (`replaceProtected`): the login always has an item with one of its two values. The file
    /// keychain goes through `write`, which refuses an item Kite can't read (the "write to an
    /// item nobody can read" trap above).
    func writeSynced(_ login: Login, password: String) -> Bool {
        guard accessGroup != nil else { return write(login, password: password, context: nil) }
        let update = [kSecValueData as String: Data(password.utf8)]
        let status = SecItemUpdate(scope(query(login)) as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            removePending(login)
            return true
        case errSecItemNotFound:
            // Also the end of an earlier replacement that stopped after deleting the old item
            // (its pending item holds the new value until this one is added).
            guard addIfMissing(login, password: password, context: nil) else { return false }
            removePending(login)
            return true
        case errSecInteractionNotAllowed, errSecAuthFailed:
            return replaceProtected(login, password: password)
        default: return false
        }
    }

    /// Marks the item that holds a synced value while it replaces a protected one: another creator
    /// code (no listing of Kite's logins shows it) and another account (it doesn't clash with the
    /// login's own item).
    private static let pendingCreator: FourCharCode = 0x4B69_5379   // 'KiSy'

    private func pendingQuery(_ login: Login) -> [String: Any] {
        var query = query(login)
        query[kSecAttrAccount as String] = login.username + "\u{1F}kite-sync"
        query[kSecAttrCreator as String] = Self.pendingCreator
        return query
    }

    private func removePending(_ login: Login) {
        _ = SecItemDelete(scope(pendingQuery(login)) as CFDictionary)
    }

    /// 1. the new value goes into a pending item; 2. the old item is deleted; 3. the pending item
    /// is renamed to the login, or, if the keychain refuses that without authentication, the
    /// login's item is added again and the pending one deleted. A failure in 1 or 2 leaves the old
    /// item as it was; a failure in 3 leaves the new value in the pending item. Either way the
    /// login is reported as not written, and password sync fetches it again later (also after a
    /// relaunch), which ends in `writeSynced`'s errSecItemNotFound branch.
    private func replaceProtected(_ login: Login, password: String, deleteContext: LAContext? = nil) -> Bool {
        // The login's own item exists here, so a pending item left from an earlier try is no one's only copy.
        removePending(login)
        guard add(pendingQuery(login), login, password: password, context: nil) else { return false }
        guard delete(login, context: deleteContext) else { removePending(login); return false }
        let rename: [String: Any] = [kSecAttrAccount as String: login.username, kSecAttrCreator as String: creator]
        if SecItemUpdate(scope(pendingQuery(login)) as CFDictionary, rename as CFDictionary) == errSecSuccess { return true }
        guard addIfMissing(login, password: password, context: nil) else { return false }
        removePending(login)
        return true
    }
}

/// Process-lifetime store for tests (`-KitePasswordStore memory`): nothing touches
/// the keychain or the disk.
final class MemoryBackend: CredentialBackend, @unchecked Sendable {
    private var items: [Login: String] = [:]
    private let lock = NSLock()
    func list() -> [Login] { lock.withLock { Array(items.keys) } }
    func read(_ login: Login, context: LAContext?) -> String? { lock.withLock { items[login] } }
    func addIfMissing(_ login: Login, password: String, context: LAContext?) -> Bool {
        lock.withLock {
            guard items[login] == nil else { return false }
            items[login] = password
            return true
        }
    }
    func write(_ login: Login, password: String, context: LAContext?) -> Bool {
        lock.withLock {
            var login = login
            login.modified = Date()
            login.created = items.keys.first { $0 == login }?.created ?? Date()
            items.removeValue(forKey: login)
            items[login] = password
        }
        return true
    }
    func delete(_ login: Login, context: LAContext?) -> Bool { lock.withLock { _ = items.removeValue(forKey: login) }; return true }
}

/// Saved logins: attributes are cached in memory (one keychain query per launch),
/// secrets are read on demand on a background queue, so a keychain prompt can never
/// block the main thread. Non-secret metadata (use counts, "never save" sites) lives
/// in a small plist; its keys are hashes, so it does not even list usernames.
@MainActor
final class PasswordStore {
    static let shared = PasswordStore()

    let isMemory: Bool
    private let backend: CredentialBackend
    /// Every keychain access of Kite's runs here (KeychainBackend.access changes a process-wide setting).
    let queue = DispatchQueue(label: "kite.passwords", qos: .userInitiated)
    private(set) var logins: [Login] = []
    private(set) var loaded = false
    private var waiting: [() -> Void] = []

    private let metaURL = AppPaths.support.appendingPathComponent("passwords.plist")
    private var never: [String] = []
    private var usage: [String: [Double]] = [:]   // hash → [last used, times used]
    private var metaSaveScheduled = false

    private init() {
        #if DEBUG
        isMemory = LaunchArguments.string("KitePasswordStore") == "memory"
        #else
        // Isolated background runs must never enumerate or read the user's saved logins.
        isMemory = AppDelegate.isBackground && LaunchArguments.string("KiteDataDir") != nil
        #endif
        backend = isMemory ? MemoryBackend() : KeychainBackend(accessGroup: KeychainBackend.signedAccessGroup)
        if !isMemory, let data = try? Data(contentsOf: metaURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            never = plist["never"] as? [String] ?? []
            usage = plist["usage"] as? [String: [Double]] ?? [:]
        }
    }

    /// Signed release builds use Kite's own data-protection keychain group (survives updates silently).
    var usesProtectedGroup: Bool { (backend as? KeychainBackend)?.accessGroup != nil }
    /// Items no longer carry a per-item biometric ACL (Touch ID is only asked in Settings ▸ Passwords).
    var usesBiometricItems: Bool { false }
    private var biometricMigrationAttempted = false

    /// The caller initiates this on the local passwords page. Keep the originals,
    /// skip already copied entries, and verify each addition before counting it.
    /// Reads are silent: a login an older build of Kite locked (macOS ties each file-keychain
    /// item to the exact build that saved it) is skipped and counted, never one dialog per login.
    func copyLegacyLogins(context: LAContext, done: @escaping @MainActor (_ copied: Int, _ locked: Int) -> Void) {
        guard usesProtectedGroup else { done(0, 0); return }
        let destination = backend
        willWrite()
        queue.async {
            let source = KeychainBackend(accessGroup: nil)
            let counts = source.listResult().map { Self.copyMissing($0, from: source, to: destination, context: context) } ?? (0, 1)
            DispatchQueue.main.async { self.whenLoaded { done(counts.0, counts.1) } }
        }
    }

    /// The first launch that stores logins in Kite's data-protection group copies the older logins
    /// it can read without asking (those this team-signed Kite saved). Once; the originals stay.
    func copyReadableLegacyLoginsOnce() {
        let flag = "passwords.legacyCopiedOnce"
        guard usesProtectedGroup, !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        let destination = backend
        willWrite()
        queue.async {
            let source = KeychainBackend(accessGroup: nil)
            _ = source.listResult().map { Self.copyMissing($0, from: source, to: destination, context: nil, verify: false) }
            DispatchQueue.main.async { self.whenLoaded {} }
        }
    }

    /// Copies what it can and counts what it can't (unreadable, or not added).
    nonisolated static func copyMissing(_ logins: [Login], from source: CredentialBackend, to destination: CredentialBackend,
                                        context: LAContext?, verify: Bool = true) -> (Int, Int) {
        let existing = Set(destination.list())
        var copied = 0, failed = 0
        for login in logins where !existing.contains(login) {
            guard let secret = source.read(login, context: nil),
                  destination.addIfMissing(login, password: secret, context: context) else { failed += 1; continue }
            if verify, destination.read(login, context: context) != secret {
                _ = destination.delete(login, context: context)
                failed += 1
                continue
            }
            copied += 1
        }
        return (copied, failed)
    }

    func keychainActions(_ done: @escaping @MainActor (_ copyOlder: Bool, _ unlock: Bool) -> Void) {
        guard let backend = backend as? KeychainBackend else { done(false, false); return }
        let current = Set(logins)
        queue.async {
            let older = backend.accessGroup != nil && KeychainBackend(accessGroup: nil).list().contains { !current.contains($0) }
            let locked = !backend.legacyAccess.blocked.isDisjoint(with: current)
            DispatchQueue.main.async { done(older, locked) }
        }
    }

    func unlockLegacyLogins(_ done: @escaping @MainActor (_ unlocked: Int, _ remaining: Int) -> Void) {
        guard let backend = backend as? KeychainBackend, backend.accessGroup == nil else { done(0, 0); return }
        queue.async {
            let interactive = KeychainBackend(accessGroup: nil, allowLegacyPrompt: true)
            let pending = backend.legacyAccess
            let count = pending.unlock(confirm: { interactive.read($0, context: nil) != nil },
                                       canReadSilently: { backend.read($0, context: nil) != nil })
            let remaining = backend.legacyAccess.blocked.count
            DispatchQueue.main.async { done(count, remaining) }
        }
    }

    // MARK: Logins

    /// Runs `body` once the login list has been read (immediately after the first time).
    func whenLoaded(_ body: @escaping () -> Void) {
        if loaded { body(); return }
        waiting.append(body)
        guard waiting.count == 1 else { return }
        reload()
    }

    /// Bumped by every write (on the main actor, when it is requested). A list read
    /// that started before the latest write may miss it: its result is shown but
    /// doesn't count as loaded, and the list is read again.
    private var generation = 0

    /// Called (on the main actor) before a write is queued.
    private func willWrite() {
        generation += 1
        loaded = false
    }

    private func reload() {
        let backend = backend
        let started = generation
        queue.async {
            let status: OSStatus
            let list: [Login]?
            if let keychain = backend as? KeychainBackend {
                let (s, found) = keychain.listWithStatus()
                status = s
                list = found
            } else {
                status = errSecSuccess
                list = backend.list()
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Older Kite builds (0.1.5–0.1.12) stored items with `.biometryAny`, which makes
                    // even silent attribute listings return `errSecInteractionNotAllowed`. Ask Touch ID
                    // once to migrate those existing items to non-biometric app-isolated storage so Kite
                    // never prompts on launch, save, sync, or autofill again.
                    if status == errSecInteractionNotAllowed, let keychain = backend as? KeychainBackend,
                       keychain.accessGroup != nil, !AppDelegate.isBackground, !self.biometricMigrationAttempted {
                        self.biometricMigrationAttempted = true
                        PasswordManager.shared.authenticateLogin("update your saved Kite passwords so Touch ID isn’t asked on launch and autofill") { ok, auth in
                            guard ok, let auth else {
                                self.finishReload(list: nil, started: started)
                                return
                            }
                            self.willWrite()
                            self.queue.async {
                                _ = keychain.migrateFromBiometricACL(context: auth)
                                AutofillStore.migrateCardsFromBiometricACL(context: auth)
                                DispatchQueue.main.async { MainActor.assumeIsolated { self.reload() } }
                            }
                        }
                        return
                    }
                    self.finishReload(list: list, started: started)
                }
            }
        }
    }

    private func finishReload(list: [Login]?, started: Int) {
        guard started == generation else { reload(); return }
        guard let list else {
            // Complete the callers, but keep the last good inventory and retry
            // on demand. A change notification here would start another scan.
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
            return
        }
        // Each login's site (a Public Suffix List lookup) once, not in every comparison:
        // sorting a few thousand logins on the main thread made ~100k lookups.
        self.logins = list.map { ($0.origin.site, $0) }
            .sorted { ($0.0, $0.1.origin.host, $0.1.username) < ($1.0, $1.1.origin.host, $1.1.username) }
            .map(\.1)
        self.loaded = true
        let waiting = self.waiting
        self.waiting = []
        waiting.forEach { $0() }
        NotificationCenter.default.post(name: .passwordsDidChange, object: nil)
    }

    /// Logins usable on `origin`: exact (same site) first, then related subdomains.
    func matches(for origin: SiteOrigin) -> (exact: [Login], related: [Login]) {
        let exact = logins.filter { $0.origin.exactlyMatches(origin) }
        let related = logins.filter { $0.origin.isRelated(to: origin) }
        let rank = { (a: Login, b: Login) in (self.lastUsed(a) ?? .distantPast) > (self.lastUsed(b) ?? .distantPast) }
        return (exact.sorted(by: rank), related.sorted(by: rank))
    }

    func password(for login: Login, context: LAContext? = nil, _ done: @escaping @MainActor (String?) -> Void) {
        let backend = backend
        queue.async {
            let secret = backend.read(login, context: context)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(secret) } }
        }
    }

    /// Reads several passwords at once (import conflicts, export).
    func passwords(for logins: [Login], context: LAContext? = nil, _ done: @escaping @MainActor ([Login: String]) -> Void) {
        let backend = backend
        queue.async {
            var out: [Login: String] = [:]
            for login in logins { out[login] = backend.read(login, context: context) }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(out) } }
        }
    }

    /// Adds or updates a login. With `replacing`, that login is removed after the
    /// new one is written (renamed username or site).
    func save(_ entries: [(Login, String)], replacing old: Login? = nil, context: LAContext? = nil, _ done: (@MainActor (Bool) -> Void)? = nil) {
        let backend = backend
        willWrite()
        queue.async {
            var ok = true
            var written: [(Login, String)] = []
            for (login, password) in entries {
                if backend.write(login, password: password, context: context) { written.append((login, password)) } else { ok = false }
            }
            var removed: Login?
            if ok, let old, !entries.contains(where: { $0.0 == old }) {
                ok = backend.delete(old, context: context)
                if ok { removed = old }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.whenLoaded {
                        // Password sync: sent from memory, nothing is read back.
                        PasswordSync.shared.localSaved(written)
                        if let removed { PasswordSync.shared.localDeleted([removed]) }
                        done?(ok)
                    }
                }
            }
        }
    }

    /// Other devices' changes (password sync): written without Touch ID (`writeSynced`) and
    /// without telling password sync back. `done` gets the logins written or deleted.
    func applySynced(saving: [(Login, String)], deleting: [Login], _ done: @escaping @MainActor (Set<Login>) -> Void) {
        let backend = backend
        willWrite()
        queue.async {
            var written = Set<Login>()
            for (login, password) in saving where backend.writeSynced(login, password: password) { written.insert(login) }
            for login in deleting where backend.delete(login, context: nil) { written.insert(login) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                let removed = deleting.filter { written.contains($0) }
                for login in removed { self.usage[Self.key(login)] = nil }
                if !removed.isEmpty { self.saveMeta() }
                self.whenLoaded { done(written) }
            } }
        }
    }

    func delete(_ login: Login, context: LAContext? = nil, _ done: (@MainActor (Bool) -> Void)? = nil) {
        let backend = backend
        willWrite()
        queue.async {
            let ok = backend.delete(login, context: context)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.whenLoaded {
                        if ok {
                            self.usage[Self.key(login)] = nil
                            self.saveMeta()
                            PasswordSync.shared.localDeleted([login])
                        }
                        done?(ok)
                    }
                }
            }
        }
    }

    /// Test cleanup (`-KitePasswordPurge host`): deletes Kite's items for one host.
    func purge(host: String, _ done: @escaping @MainActor (Int) -> Void) {
        whenLoaded {
            let doomed = self.logins.filter { $0.origin.host == host }
            let backend = self.backend
            self.willWrite()
            self.queue.async {
                let count = doomed.filter { backend.delete($0, context: nil) }.count
                DispatchQueue.main.async { MainActor.assumeIsolated { done(count) } }
            }
        }
    }

    // MARK: Metadata

    var neverSaved: [String] { never }
    func isNeverSaved(_ origin: SiteOrigin) -> Bool { never.contains(origin.string) }
    func setNeverSave(_ origin: String, _ value: Bool) {
        let changed = never.contains(origin) != value
        never.removeAll { $0 == origin }
        if value { never.append(origin) }
        saveMeta()
        if changed { PasswordSync.shared.localNeverSave(origin, value) }
        NotificationCenter.default.post(name: .passwordsDidChange, object: nil)
    }

    func markUsed(_ login: Login) {
        let key = Self.key(login)
        let count = usage[key]?.last ?? 0
        usage[key] = [Date().timeIntervalSince1970, count + 1]
        saveMeta()
    }

    func lastUsed(_ login: Login) -> Date? { usage[Self.key(login)].map { Date(timeIntervalSince1970: $0[0]) } }
    func timesUsed(_ login: Login) -> Int { Int(usage[Self.key(login)]?.last ?? 0) }

    private static func key(_ login: Login) -> String {
        SHA256.hash(data: Data(login.id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func saveMeta() {
        guard !isMemory, !metaSaveScheduled else { return }
        metaSaveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                self.metaSaveScheduled = false
                let plist: [String: Any] = ["never": self.never, "usage": self.usage]
                guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) else { return }
                let url = self.metaURL
                self.queue.async { try? data.write(to: url, options: .atomic) }
            }
        }
    }

    // MARK: Generator

    /// 20 characters from a CSPRNG (SystemRandomNumberGenerator), with at least one
    /// lowercase letter, uppercase letter, digit and symbol; no look-alike characters.
    static func generatePassword(length: Int = 20) -> String {
        let sets = [Array("abcdefghijkmnpqrstuvwxyz"), Array("ABCDEFGHJKLMNPQRSTUVWXYZ"), Array("23456789"), Array("-_.!@#$%")]
        let all = sets.flatMap { $0 }
        var rng = SystemRandomNumberGenerator()
        while true {
            let chars = (0..<length).map { _ in all.randomElement(using: &rng)! }
            if sets.allSatisfy({ set in chars.contains { set.contains($0) } }) { return String(chars) }
        }
    }
}

extension Notification.Name {
    /// Saved logins or the "never save" list changed.
    static let passwordsDidChange = Notification.Name("KitePasswordsDidChange")
}
