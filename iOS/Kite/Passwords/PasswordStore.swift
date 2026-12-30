import Foundation
import Security
import LocalAuthentication
import WebKit
import CryptoKit
import BlockerKit

/// scheme://host[:port] of a page or frame. `port` is 0 for the scheme's default.
/// Ported from the Mac app (Sources/Kite/Passwords/PasswordStore.swift).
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

    init?(url: URL?) {
        guard let url, let scheme = url.scheme, let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: url.port ?? 0)
    }

    /// Parses "https://site/..." and bare "site.com/..." (assumed https).
    init?(string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        self.init(url: URL(string: text.contains("://") ? text : "https://" + text))
    }

    var string: String { "\(scheme)://\(host)" + (port == 0 ? "" : ":\(port)") }
    /// Host without "www.", for display and matching.
    var bareHost: String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    var display: String { bareHost + (port == 0 ? "" : ":\(port)") }
    /// https, or a loopback host (browsers treat those as secure contexts).
    var isSecure: Bool { scheme == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) }
    /// Registrable domain ("eTLD+1") by the Public Suffix List, private suffixes included:
    /// `alice.github.io` and `evil.github.io` are different sites. (BlockerKit's list.)
    var site: String { Self.registrable(bareHost) }

    static func registrable(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if !host.contains(".") || host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        return ContentBlocker.site(for: host)
    }

    /// Whether a login saved for `self` may be offered on `page`: same host (ignoring
    /// "www."), same port, same scheme (an http login may be used on https, not back).
    func exactlyMatches(_ page: SiteOrigin) -> Bool {
        bareHost == page.bareHost && port == page.port && (scheme == page.scheme || (scheme == "http" && page.scheme == "https"))
    }

    /// Same registrable domain but another host: offered with its host shown, never
    /// filled automatically.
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
}

/// Where secrets are kept. Calls run on the store's background queue.
protocol CredentialBackend: AnyObject, Sendable {
    func list() -> [Login]?
    func read(_ login: Login) -> String?
    /// Adds the login or replaces its password.
    func write(_ login: Login, password: String) -> Bool
    func delete(_ login: Login) -> Bool
}

/// The Mac's calls (Sources/Kite/Autofill/AutofillStore.swift is compiled unchanged). iOS
/// items carry no access control of their own: Kite asks for Face ID itself (PasswordAuth),
/// so the context goes unused.
extension CredentialBackend {
    func read(_ login: Login, context: LAContext?) -> String? { read(login) }
    func write(_ login: Login, password: String, context: LAContext?) -> Bool { write(login, password: password) }
    func delete(_ login: Login, context: LAContext?) -> Bool { delete(login) }
}

/// The iOS keychain: internet-password items of this app, device-only and readable only
/// while the device is unlocked (never in backups, never synced). Kite asks for Face ID /
/// the passcode itself before a password is filled or shown (PasswordAuth).
final class KeychainBackend: CredentialBackend, @unchecked Sendable {
    /// Tells Kite's kinds of items apart: passwords ('Kite'), payment cards (AutofillStore).
    private let creator: FourCharCode
    private let label: String?

    /// `accessGroup` is the Mac's; iOS uses the app's own keychain group.
    init(accessGroup: String? = nil, creator: FourCharCode = 0x4B69_7465, label: String? = nil) {
        self.creator = creator
        self.label = label
    }

    static let signedAccessGroup: String? = nil

    /// The Mac's one-time move of items saved under a `.biometryAny` access control (Mac
    /// builds 0.1.5 to 0.1.12). iOS items never carried one (`kSecAttrAccessible` only), so
    /// there is nothing to move; `signedAccessGroup` is nil, so the shared AutofillStore
    /// never calls this either.
    @discardableResult
    func migrateFromBiometricACL(context: LAContext) -> Int { 0 }

    private func query(_ login: Login) -> [String: Any] {
        [kSecClass as String: kSecClassInternetPassword,
         kSecAttrServer as String: login.origin.host,
         kSecAttrProtocol as String: login.origin.scheme == "https" ? kSecAttrProtocolHTTPS : kSecAttrProtocolHTTP,
         kSecAttrPort as String: login.origin.port,
         kSecAttrAccount as String: login.username,
         kSecAttrCreator as String: creator,
         kSecAttrSynchronizable as String: false]
    }

    func list() -> [Login]? {
        let query: [String: Any] = [kSecClass as String: kSecClassInternetPassword,
                                    kSecAttrCreator as String: creator,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            let proto = item[kSecAttrProtocol as String] as? String
            let scheme = proto == (kSecAttrProtocolHTTP as String) ? "http" : "https"
            guard let host = item[kSecAttrServer as String] as? String,
                  let origin = SiteOrigin(scheme: scheme, host: host, port: item[kSecAttrPort as String] as? Int ?? 0) else { return nil }
            return Login(origin: origin, username: item[kSecAttrAccount as String] as? String ?? "",
                         created: item[kSecAttrCreationDate as String] as? Date,
                         modified: item[kSecAttrModificationDate as String] as? Date)
        }
    }

    func read(_ login: Login) -> String? {
        var query = query(login)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ login: Login, password: String) -> Bool {
        let data = Data(password.utf8)
        let status = SecItemUpdate(query(login) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query(login)
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = label ?? login.origin.display
        item[kSecAttrDescription as String] = label ?? "Kite web form password"
        item[kSecAttrAuthenticationType as String] = kSecAttrAuthenticationTypeHTMLForm
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func delete(_ login: Login) -> Bool {
        let status = SecItemDelete(query(login) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Process-lifetime store (unit tests, UI-test runs): nothing touches the keychain.
final class MemoryBackend: CredentialBackend, @unchecked Sendable {
    private var items: [Login: String] = [:]
    private let lock = NSLock()
    func list() -> [Login]? { lock.withLock { Array(items.keys) } }
    func read(_ login: Login) -> String? { lock.withLock { items[login] } }
    func write(_ login: Login, password: String) -> Bool {
        lock.withLock {
            var login = login
            login.created = items.keys.first { $0 == login }?.created ?? Date()
            login.modified = Date()
            items.removeValue(forKey: login)
            items[login] = password
        }
        return true
    }
    func delete(_ login: Login) -> Bool { lock.withLock { _ = items.removeValue(forKey: login) }; return true }
}

extension Notification.Name {
    /// Saved logins or the "never save" list changed.
    static let passwordsDidChange = Notification.Name("KitePasswordsDidChange")
}

/// Saved logins: attributes cached in memory (one keychain query, on first use, off
/// the main thread), secrets read on demand on a background queue. Non-secret metadata
/// (use counts, "never save" sites) lives in a small plist whose keys are hashes, so it
/// does not even list usernames.
@MainActor
final class PasswordStore {
    static let shared: PasswordStore = {
        if BrowserData.isUITestRun || BrowserData.isUnitTestRun { return PasswordStore(backend: MemoryBackend(), metaURL: nil) }
        return PasswordStore(backend: KeychainBackend(), metaURL: BrowserData.directory.appendingPathComponent("passwords.plist"))
    }()

    let isMemory: Bool
    private let backend: CredentialBackend
    /// Every keychain call runs here (AutofillStore's card numbers too).
    let queue = DispatchQueue(label: "kite.passwords", qos: .userInitiated)
    private(set) var logins: [Login] = []
    private(set) var loaded = false
    private var waiting: [() -> Void] = []
    /// Bumped by every write: a list read that started before the latest write is shown
    /// but read again.
    private var generation = 0

    private let metaURL: URL?
    private var metaLoaded = false
    private var never: [String] = []
    private var usage: [String: [Double]] = [:]   // hash → [last used, times used]
    private lazy var metaSaver = SaveScheduler { [weak self] in self?.saveMeta() }

    init(backend: CredentialBackend, metaURL: URL?) {
        self.backend = backend
        self.metaURL = metaURL
        isMemory = backend is MemoryBackend
    }

    // MARK: Logins

    /// Runs `body` once the login list has been read (immediately after the first time).
    func whenLoaded(_ body: @escaping () -> Void) {
        if loaded { body(); return }
        waiting.append(body)
        guard waiting.count == 1 else { return }
        reload()
    }

    private func willWrite() {
        generation += 1
        loaded = false
    }

    private func reload() {
        let backend = backend
        let started = generation
        queue.async {
            let list = backend.list()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard started == self.generation else { self.reload(); return }
                    guard let list else {
                        let callbacks = self.waiting
                        self.waiting = []
                        callbacks.forEach { $0() }
                        return
                    }
                    self.logins = list.sorted { ($0.origin.site, $0.origin.host, $0.username) < ($1.origin.site, $1.origin.host, $1.username) }
                    self.loaded = true
                    let waiting = self.waiting
                    self.waiting = []
                    waiting.forEach { $0() }
                    NotificationCenter.default.post(name: .passwordsDidChange, object: nil)
                }
            }
        }
    }

    /// Logins usable on `origin`: exact (same site) first, then related subdomains;
    /// most recently used first.
    func matches(for origin: SiteOrigin) -> (exact: [Login], related: [Login]) {
        let exact = logins.filter { $0.origin.exactlyMatches(origin) }
        let related = logins.filter { $0.origin.isRelated(to: origin) }
        let rank = { (a: Login, b: Login) in (self.lastUsed(a) ?? .distantPast) > (self.lastUsed(b) ?? .distantPast) }
        return (exact.sorted(by: rank), related.sorted(by: rank))
    }

    func password(for login: Login, _ done: @escaping @MainActor (String?) -> Void) {
        let backend = backend
        queue.async {
            let secret = backend.read(login)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(secret) } }
        }
    }

    func passwords(for logins: [Login], _ done: @escaping @MainActor ([Login: String]) -> Void) {
        let backend = backend
        queue.async {
            var out: [Login: String] = [:]
            for login in logins { out[login] = backend.read(login) }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(out) } }
        }
    }

    /// Adds or updates logins. With `replacing`, that login is removed after the new one
    /// is written (renamed username or site).
    func save(_ entries: [(Login, String)], replacing old: Login? = nil, _ done: (@MainActor (Bool) -> Void)? = nil) {
        let backend = backend
        willWrite()
        queue.async {
            var ok = true
            for (login, password) in entries { ok = backend.write(login, password: password) && ok }
            if ok, let old, !entries.contains(where: { $0.0 == old }) { ok = backend.delete(old) }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.whenLoaded {
                if ok { PasswordSync.didSave(self, entries, replacing: old) }   // password sync (PasswordSync.swift)
                done?(ok)
            } } }
        }
    }

    func delete(_ login: Login, _ done: (@MainActor (Bool) -> Void)? = nil) {
        let backend = backend
        loadMeta()
        willWrite()
        queue.async {
            let ok = backend.delete(login)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.whenLoaded {
                if ok {
                    self.usage[Self.key(login)] = nil
                    self.metaSaver.schedule()
                    PasswordSync.didDelete(self, login)
                }
                done?(ok)
            } } }
        }
    }

    // MARK: Metadata

    private func loadMeta() {
        guard !metaLoaded else { return }
        metaLoaded = true
        guard let metaURL, let data = try? Data(contentsOf: metaURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        never = plist["never"] as? [String] ?? []
        usage = plist["usage"] as? [String: [Double]] ?? [:]
    }

    var neverSaved: [String] { loadMeta(); return never }
    func isNeverSaved(_ origin: SiteOrigin) -> Bool { loadMeta(); return never.contains(origin.string) }

    func setNeverSave(_ origin: String, _ value: Bool) {
        loadMeta()
        if never.contains(origin) != value { PasswordSync.didSetNeverSave(self, origin, value) }   // password sync
        never.removeAll { $0 == origin }
        if value { never.append(origin) }
        metaSaver.schedule()
        NotificationCenter.default.post(name: .passwordsDidChange, object: nil)
    }

    func markUsed(_ login: Login) {
        loadMeta()
        let key = Self.key(login)
        let count = usage[key]?.last ?? 0
        usage[key] = [Date().timeIntervalSince1970, count + 1]
        metaSaver.schedule()
    }

    func lastUsed(_ login: Login) -> Date? { loadMeta(); return usage[Self.key(login)].map { Date(timeIntervalSince1970: $0[0]) } }

    private static func key(_ login: Login) -> String {
        SHA256.hash(data: Data(login.id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func saveMeta() {
        guard let metaURL else { return }
        let plist: [String: Any] = ["never": never, "usage": usage]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) else { return }
        queue.async { try? data.write(to: metaURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }

    // MARK: Generator

    /// Strong password, Safari's format: three groups of six from a CSPRNG
    /// ("abcdef-ghijkl-mnopqr"), with at least one uppercase letter and one digit and
    /// no look-alike characters (Safari's: 71 bits; fits most sites' rules).
    nonisolated static func generatePassword() -> String {
        let lower = Array("abcdefghijkmnpqrstuvwxyz"), upper = Array("ABCDEFGHJKLMNPQRSTUVWXYZ"), digits = Array("23456789")
        var rng = SystemRandomNumberGenerator()
        while true {
            var chars = (0..<18).map { _ in lower.randomElement(using: &rng)! }
            var slots = Array(0..<18).shuffled(using: &rng)
            chars[slots.removeLast()] = upper.randomElement(using: &rng)!
            chars[slots.removeLast()] = digits.randomElement(using: &rng)!
            let text = String(chars)
            let groups = [text.prefix(6), text.dropFirst(6).prefix(6), text.dropFirst(12)]
            let password = groups.joined(separator: "-")
            if password.contains(where: \.isUppercase) && password.contains(where: \.isNumber) { return password }
        }
    }
}
