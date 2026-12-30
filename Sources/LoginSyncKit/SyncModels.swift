import Foundation
import CryptoKit

// The data that goes between devices. One payload per site (registrable domain): every login
// cookie and localStorage item of that site, each with the time it last changed. A deleted
// cookie or item stays as a tombstone (no value) so the deletion reaches the other devices.
// Payloads only ever travel encrypted (CloudKit `encryptedValues`, or the test transport's
// sealed files); nothing here is logged or written to disk in the clear.

/// One synced value: a cookie or a storage item. `value == nil` is a deletion (tombstone).
public struct SyncEntry: Codable, Equatable, Sendable {
    public var value: Data?
    /// When the value changed on the device that changed it (last write wins).
    public var modified: Date

    public init(value: Data?, modified: Date) {
        self.value = value
        self.modified = modified
    }

    enum CodingKeys: String, CodingKey { case value = "v", modified = "m" }

    /// Last write wins; equal times are decided the same way on every device (the larger
    /// digest wins, a value beats a tombstone), so all devices converge.
    public func wins(over other: SyncEntry) -> Bool {
        if modified != other.modified { return modified > other.modified }
        switch (value, other.value) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case (let a?, let b?): return SyncDigest.plain(a) > SyncDigest.plain(b)
        }
    }
}

/// Everything synced for one site.
public struct SitePayload: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    /// Registrable domain ("google.com"), lowercase.
    public var site: String
    public var entries: [String: SyncEntry]
    /// When the user last signed in to the site, on any device (nil: not noticed). It outranks the
    /// entries' times: cookies a site hands a signed-out visitor are often newer than the session.
    public var signedIn: Date?

    public init(site: String, entries: [String: SyncEntry], signedIn: Date? = nil) {
        self.version = Self.currentVersion
        self.site = site
        self.entries = entries
        self.signedIn = signedIn
    }

    enum CodingKeys: String, CodingKey { case version = "ver", site = "s", entries = "e", signedIn = "a" }
}

/// Entry keys. Fields are separated by U+001F (never in cookie names, domains, paths or origins).
public enum SyncKey {
    static let separator: Character = "\u{1F}"

    public enum Kind: String, Sendable { case cookie = "c", localStorage = "l" }

    public static func cookie(name: String, domain: String, path: String, partition: String?) -> String {
        var key = "c\(separator)\(name)\(separator)\(domain.lowercased())\(separator)\(path)"
        if let partition, !partition.isEmpty { key += "\(separator)\(partition)" }
        return key
    }

    public static func localStorage(origin: String, key: String) -> String {
        "l\(separator)\(origin)\(separator)\(key)"
    }

    public static func kind(of key: String) -> Kind? {
        key.first.flatMap { Kind(rawValue: String($0)) }
    }

    /// The origin and item key of a localStorage entry key.
    public static func storageParts(_ key: String) -> (origin: String, key: String)? {
        let parts = key.split(separator: separator, maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "l" else { return nil }
        return (String(parts[1]), String(parts[2]))
    }
}

/// A cookie with every attribute HTTPCookie exposes, in a stable, portable form.
public struct PortableCookie: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    /// Seconds since 1970, whole seconds; nil for a session cookie.
    public var expires: Double?
    public var secure: Bool
    public var httpOnly: Bool
    /// "lax", "strict", "none", or nil (the site set none).
    public var sameSite: String?
    /// Other string-valued properties WebKit reports (Version, Comment, Port, partition…).
    public var extra: [String: String]?

    enum CodingKeys: String, CodingKey {
        case name = "n", value = "v", domain = "d", path = "p", expires = "x", secure = "s", httpOnly = "h", sameSite = "ss", extra = "o"
    }

    /// Property keys handled explicitly (everything else that is a string goes to `extra`).
    static let known: Set<String> = ["Name", "Value", "Domain", "Path", "Expires", "Secure", "HttpOnly", "SameSite",
                                     "Discard", "Created", "Max-Age", "MaxAge", "OriginURL", "sameSitePolicy", "SetByJavaScript"]

    public init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path.isEmpty ? "/" : cookie.path
        expires = cookie.isSessionOnly ? nil : cookie.expiresDate.map { $0.timeIntervalSince1970.rounded(.down) }
        secure = cookie.isSecure
        httpOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy?.rawValue.lowercased()
        var extra: [String: String] = [:]
        for (key, value) in cookie.properties ?? [:] where !Self.known.contains(key.rawValue) {
            if let text = value as? String { extra[key.rawValue] = text }
            else if let number = value as? NSNumber { extra[key.rawValue] = number.stringValue }
        }
        self.extra = extra.isEmpty ? nil : extra
    }

    /// The partition (storage partition / top-level site) of a partitioned cookie, if WebKit reports one.
    public var partition: String? {
        extra?["StoragePartition"] ?? extra?["Partition"] ?? extra?["PartitionKey"]
    }

    public var key: String { SyncKey.cookie(name: name, domain: domain, path: path, partition: partition) }

    /// Host the cookie belongs to, without a leading dot.
    public var host: String { domain.hasPrefix(".") ? String(domain.dropFirst()).lowercased() : domain.lowercased() }

    public var expiresDate: Date? { expires.map { Date(timeIntervalSince1970: $0) } }

    public func isExpired(at date: Date = Date()) -> Bool { expires.map { $0 <= date.timeIntervalSince1970 } ?? false }

    public var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path,
        ]
        if let expires { properties[.expires] = Date(timeIntervalSince1970: expires) } else { properties[.discard] = "TRUE" }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { 
            properties[.sameSitePolicy] = sameSite == "strict" ? HTTPCookieStringPolicy.sameSiteStrict
                : sameSite == "lax" ? .sameSiteLax : HTTPCookieStringPolicy(rawValue: sameSite)   // "none"
        }
        for (key, value) in extra ?? [:] where properties[HTTPCookiePropertyKey(key)] == nil {
            properties[HTTPCookiePropertyKey(key)] = value
        }
        return HTTPCookie(properties: properties)
    }

    /// The attributes that make two cookies "the same login": everything but the expiry.
    var identityData: Data {
        var copy = self
        copy.expires = nil
        return SyncCodec.stable(copy)
    }

    public var data: Data { SyncCodec.stable(self) }

    public static func decode(_ data: Data) -> PortableCookie? { try? JSONDecoder().decode(PortableCookie.self, from: data) }
}

/// Digests that stand in for values in what Kite keeps on disk (never the values themselves).
public enum SyncDigest {
    /// Unsalted, for deterministic tie-breaks between devices (never stored).
    static func plain(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Keyed with this device's secret salt, so a digest on disk can't be matched against guesses.
    static func salted(_ data: Data, salt: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: salt))
        return Data(mac.prefix(16)).base64EncodedString()
    }
}

/// Encoding of payloads for transport: compact JSON, LZFSE-compressed.
public enum SyncCodec {
    /// CloudKit refuses records over 1 MB; payloads stay well under it.
    public static let maxPayloadBytes = 900_000

    static func stable<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data()
    }

    public static func encode(_ payload: SitePayload) -> Data? {
        let json = stable(payload)
        guard let compressed = try? (json as NSData).compressed(using: .lzfse) as Data else { return nil }
        var out = Data([0x4B, 0x31])   // "K1": format marker
        out.append(compressed)
        return out
    }

    public static func decode(_ data: Data) -> SitePayload? {
        guard data.count > 2, data[data.startIndex] == 0x4B, data[data.startIndex + 1] == 0x31,
              let json = try? (data.dropFirst(2) as NSData).decompressed(using: .lzfse) as Data,
              let payload = try? JSONDecoder().decode(SitePayload.self, from: json),
              payload.version <= SitePayload.currentVersion else { return nil }
        return payload
    }

    /// The payload encoded within CloudKit's limit: storage items go first (largest first), then
    /// the oldest tombstones; cookies are what signs a user in, so they stay longest.
    public static func encodeFitting(_ payload: SitePayload) -> Data? {
        if let data = encode(payload), data.count <= maxPayloadBytes { return data }
        var trimmed = payload
        let storage = trimmed.entries.filter { SyncKey.kind(of: $0.key) == .localStorage }
            .sorted { ($0.value.value?.count ?? 0) > ($1.value.value?.count ?? 0) }
        for (key, _) in storage {
            trimmed.entries[key] = nil
            if let data = encode(trimmed), data.count <= maxPayloadBytes { return data }
        }
        let tombstones = trimmed.entries.filter { $0.value.value == nil }.sorted { $0.value.modified < $1.value.modified }
        for (key, _) in tombstones {
            trimmed.entries[key] = nil
            if let data = encode(trimmed), data.count <= maxPayloadBytes { return data }
        }
        return nil
    }
}
