import Foundation
import Security

/// Passwords, cookies and settings of other browsers. Everything is read from
/// copies (or read-only), off the main thread; secrets stay in memory only until
/// they are handed to Kite's PasswordStore / cookie store.
extension BrowserImport {
    // MARK: Safe Storage (Chromium's encryption key, in the login keychain)

    /// Self-test only: Safe Storage passwords by service, instead of the Keychain.
    nonisolated(unsafe) static var testSafeStorage: [String: String]?
    /// Keychain reads made (the self-test checks it stays 0).
    nonisolated(unsafe) static var keychainReads = 0

    /// Test runs (background mode, in-memory passwords, fixtures) never touch the Keychain.
    static var keychainForbidden: Bool {
        testRoot != nil || LaunchArguments.bool("KiteBackground") || LaunchArguments.string("KitePasswordStore") == "memory"
    }

    /// The AES key a Chromium browser encrypts passwords and cookies with. Reading
    /// the "… Safe Storage" item makes macOS ask the user once ("Kite wants to use
    /// your confidential information…"); this blocks the calling (background) thread
    /// until they answer.
    static func chromiumKey(for source: Source) throws -> Data {
        guard let service = source.safeStorage else { throw Failure.unreadable }
        let password: Data
        if let test = testSafeStorage {
            guard let value = test[service] else { throw Failure.message("No test key for \(service).") }
            password = Data(value.utf8)
        } else {
            guard !keychainForbidden else { throw Failure.message("Keychain access is turned off in test runs.") }
            keychainReads += 1
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: service,
                                        kSecMatchLimit as String: kSecMatchLimitOne,
                                        kSecReturnData as String: true]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data, !data.isEmpty else { throw Failure.unreadable }
                password = data
            case errSecItemNotFound:
                throw Failure.message("\(source.browser) has no encryption key in your keychain (open it once, then try again).")
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
                throw Failure.message("macOS access to “\(service)” was denied, so \(source.browser)’s passwords and sign-ins couldn’t be read. Import again and choose Allow.")
            default:
                throw Failure.message("The keychain couldn’t give Kite “\(service)” (error \(status)).")
            }
        }
        guard let key = ImportCrypto.chromiumKey(safeStoragePassword: password) else { throw Failure.unreadable }
        return key
    }

    // MARK: Passwords

    struct ImportedLogin {
        var login: Login
        var password: String
        /// Unix seconds the password was last changed (newest wins across browsers).
        var modified: Double
        var source: String
    }

    struct PasswordRead {
        var logins: [ImportedLogin] = []
        /// Origins the user chose "Never save" for.
        var never: [String] = []
        /// Rows without a password, with a non-web origin, or that didn't decrypt.
        var skipped = 0
        var undecryptable = 0
    }

    static func chromiumTime(_ micros: Int64) -> Double { micros == 0 ? 0 : Double(micros) / 1_000_000 - 11_644_473_600 }

    static func readChromiumPasswords(_ source: Source, key: Data) throws -> PasswordRead {
        var read = PasswordRead()
        var seen: [Login: Int] = [:]   // → index in read.logins
        var opened = false
        for name in ["Login Data", "Login Data For Account"] {
            let file = source.directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let db = try ImportDB(copyOf: file)
            opened = true
            let columns = db.columns("logins")
            let modified = columns.contains("date_password_modified") ? "date_password_modified" : "date_created"
            try db.each("""
                SELECT origin_url, signon_realm, username_value, password_value, blacklisted_by_user, \(modified), date_created FROM logins
                """) { row in
                let origin = SiteOrigin(string: row.text(0)) ?? SiteOrigin(string: row.text(1))
                if row.int(4) != 0 {
                    if let origin { read.never.append(origin.string) }
                    return true
                }
                let blob = row.blob(3)
                guard let origin, !blob.isEmpty else { read.skipped += 1; return true }
                guard let plain = ImportCrypto.chromiumDecrypt(blob, key: key), let password = String(data: plain, encoding: .utf8),
                      !password.isEmpty else { read.undecryptable += 1; return true }
                let login = Login(origin: origin, username: row.text(2))
                let item = ImportedLogin(login: login, password: password,
                                         modified: chromiumTime(max(row.int(5), row.int(6))), source: source.displayName)
                // In both the profile and the account store: the copy changed last wins.
                if let index = seen[login] {
                    if item.modified > read.logins[index].modified { read.logins[index] = item }
                } else {
                    seen[login] = read.logins.count
                    read.logins.append(item)
                }
                return true
            }
        }
        if !opened { throw Failure.unreadable }
        return read
    }

    enum PrimaryPasswordState { case none, required, unsupported }

    /// key4.db's global salt, password check and private keys (read from a copy).
    private static func firefoxKeyDB(_ source: Source) throws -> (salt: Data, check: Data, keys: [(a11: Data, a102: Data)]) {
        let file = source.directory.appendingPathComponent("key4.db")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if FileManager.default.fileExists(atPath: source.directory.appendingPathComponent("key3.db").path) {
                throw Failure.message("This \(source.browser) profile is too old (key3.db). Open it in a current \(source.browser) once, then import again.")
            }
            throw Failure.unreadable
        }
        let db = try ImportDB(copyOf: file)
        var salt = Data(), check = Data()
        try db.each("SELECT item1, item2 FROM metaData WHERE id = 'password'") { row in
            salt = row.blob(0); check = row.blob(1); return false
        }
        var keys: [(Data, Data)] = []
        try db.each("SELECT a11, a102 FROM nssPrivate") { row in
            let a11 = row.blob(0)
            if !a11.isEmpty { keys.append((a11, row.blob(1))) }
            return true
        }
        guard !check.isEmpty else { throw Failure.unreadable }
        return (salt, check, keys)
    }

    /// Whether a Firefox profile's saved logins are protected by a primary password.
    static func firefoxPrimaryPasswordState(_ source: Source) -> PrimaryPasswordState {
        guard let db = try? firefoxKeyDB(source) else { return .unsupported }
        switch ImportCrypto.nssKeys(globalSalt: db.salt, passwordCheck: db.check, privateKeys: db.keys, primaryPassword: "") {
        case .keys: return .none
        case .wrongPassword: return .required
        case .unsupported: return .unsupported
        }
    }

    static func checkFirefoxPrimaryPassword(_ source: Source, _ password: String) -> Bool {
        guard let db = try? firefoxKeyDB(source),
              case .keys = ImportCrypto.nssKeys(globalSalt: db.salt, passwordCheck: db.check, privateKeys: db.keys,
                                                primaryPassword: password) else { return false }
        return true
    }

    static func readFirefoxPasswords(_ source: Source, primaryPassword: String?) throws -> PasswordRead {
        let data = try readData(source.directory.appendingPathComponent("logins.json"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
        let entries = json["logins"] as? [[String: Any]] ?? []
        var read = PasswordRead()
        guard !entries.isEmpty else { return read }
        let db = try firefoxKeyDB(source)
        let keys: [Data: Data]
        switch ImportCrypto.nssKeys(globalSalt: db.salt, passwordCheck: db.check, privateKeys: db.keys, primaryPassword: primaryPassword ?? "") {
        case .keys(let found): keys = found
        case .wrongPassword:
            throw Failure.message(primaryPassword == nil
                ? "\(source.browser)’s passwords are protected by a primary password. Import again and enter it when asked."
                : "The primary password for \(source.browser) wasn’t right, so its passwords were skipped.")
        case .unsupported:
            throw Failure.message("\(source.browser)’s password database uses a format Kite doesn’t know.")
        }
        var seen = Set<Login>()
        for entry in entries {
            guard let host = entry["hostname"] as? String, let origin = SiteOrigin(string: host) else { read.skipped += 1; continue }
            guard let user = (entry["encryptedUsername"] as? String).flatMap({ ImportCrypto.firefoxDecrypt($0, keys: keys) }),
                  let password = (entry["encryptedPassword"] as? String).flatMap({ ImportCrypto.firefoxDecrypt($0, keys: keys) }) else {
                read.undecryptable += 1; continue
            }
            guard !password.isEmpty else { read.skipped += 1; continue }
            let login = Login(origin: origin, username: user)
            guard seen.insert(login).inserted else { continue }
            let changed = (entry["timePasswordChanged"] as? NSNumber)?.doubleValue ?? (entry["timeCreated"] as? NSNumber)?.doubleValue ?? 0
            read.logins.append(ImportedLogin(login: login, password: password, modified: changed / 1000, source: source.displayName))
        }
        return read
    }

    // MARK: Cookies

    struct CookieRead {
        var cookies: [HTTPCookie] = []
        var expired = 0
        /// Partitioned (CHIPS) and container cookies, which Kite can't store as such.
        var unsupported = 0
        var undecryptable = 0
    }

    enum SameSite { case none, lax, strict }

    /// An HTTPCookie with every attribute (host-only = no leading dot).
    static func makeCookie(domain: String, name: String, value: String, path: String, expires: Date?, secure: Bool,
                           httpOnly: Bool, sameSite: SameSite) -> HTTPCookie? {
        guard !domain.isEmpty, !name.isEmpty else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .domain: domain, .name: name, .value: value, .path: path.isEmpty ? "/" : path, .version: "0",
        ]
        if let expires { properties[.expires] = expires } else { properties[.discard] = "TRUE" }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        switch sameSite {
        case .lax: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
        case .strict: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
        case .none: break
        }
        return HTTPCookie(properties: properties)
    }

    static func chromiumCookiesFile(_ source: Source) -> URL? {
        let fm = FileManager.default
        for name in ["Network/Cookies", "Cookies"] {
            let file = source.directory.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// Streams the cookies in batches of `batch`.
    static func readChromiumCookies(_ source: Source, key: Data, batch: Int = 500, _ body: (CookieRead) -> Void) throws {
        guard let file = chromiumCookiesFile(source) else { throw Failure.unreadable }
        let db = try ImportDB(copyOf: file)
        let columns = db.columns("cookies")
        func column(_ name: String, _ fallback: String) -> String { columns.contains(name) ? name : fallback }
        let now = Date().timeIntervalSince1970
        var read = CookieRead()
        try db.each("""
            SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly,
                   \(column("samesite", "-1")), \(column("has_expires", "1")), \(column("is_persistent", "1")),
                   \(column("top_frame_site_key", "''")) FROM cookies
            """) { row in
            let host = row.text(0)
            if !row.text(11).isEmpty { read.unsupported += 1; return true }
            let persistent = row.int(9) != 0 && row.int(10) != 0 && row.int(5) != 0
            let expires = persistent ? chromiumTime(row.int(5)) : nil
            if let expires, expires <= now { read.expired += 1; return true }
            var value = row.text(2)
            let encrypted = row.blob(3)
            if !encrypted.isEmpty {
                guard var plain = ImportCrypto.chromiumDecrypt(encrypted, key: key) else { read.undecryptable += 1; return true }
                // Cookies DB version 24+: SHA-256(host_key) comes first (a check against swapped rows).
                if plain.count >= 32, plain.prefix(32) == ImportCrypto.sha256(Data(host.utf8)) { plain = Data(plain.dropFirst(32)) }
                guard let text = String(data: plain, encoding: .utf8) else { read.undecryptable += 1; return true }
                value = text
            }
            let sameSite: SameSite = row.int(8) == 1 ? .lax : row.int(8) == 2 ? .strict : .none
            if let cookie = makeCookie(domain: host, name: row.text(1), value: value, path: row.text(4),
                                       expires: expires.map { Date(timeIntervalSince1970: min($0, 253_402_300_799)) },
                                       secure: row.int(6) != 0, httpOnly: row.int(7) != 0, sameSite: sameSite) {
                read.cookies.append(cookie)
            }
            if read.cookies.count >= batch { body(read); read = CookieRead() }
            return true
        }
        body(read)
    }

    static func readFirefoxCookies(_ source: Source, batch: Int = 500, _ body: (CookieRead) -> Void) throws {
        let db = try ImportDB(copyOf: source.directory.appendingPathComponent("cookies.sqlite"))
        let columns = db.columns("moz_cookies")
        let now = Date().timeIntervalSince1970
        var read = CookieRead()
        try db.each("""
            SELECT host, name, value, path, expiry, isSecure, isHttpOnly, \(columns.contains("sameSite") ? "sameSite" : "0"),
                   \(columns.contains("originAttributes") ? "originAttributes" : "''") FROM moz_cookies
            """) { row in
            // Containers and partitioned (first-party isolated) cookies: not Kite's default jar.
            if !row.text(8).isEmpty { read.unsupported += 1; return true }
            var expiry = Double(row.int(4))
            if expiry > 100_000_000_000 { expiry /= 1000 }   // newer Firefox stores milliseconds
            if expiry > 0, expiry <= now { read.expired += 1; return true }
            let sameSite: SameSite = row.int(7) == 1 ? .lax : row.int(7) == 2 ? .strict : .none
            if let cookie = makeCookie(domain: row.text(0), name: row.text(1), value: row.text(2), path: row.text(3),
                                       expires: expiry > 0 ? Date(timeIntervalSince1970: min(expiry, 253_402_300_799)) : nil,
                                       secure: row.int(5) != 0, httpOnly: row.int(6) != 0, sameSite: sameSite) {
                read.cookies.append(cookie)
            }
            if read.cookies.count >= batch { body(read); read = CookieRead() }
            return true
        }
        body(read)
    }

    /// Safari's (or Safari Technology Preview's) cookie jar, inside its container: Full Disk Access.
    static func safariCookiesFile(_ source: Source) -> URL {
        let id = source.bundleIDs.first ?? "com.apple.Safari"
        let container = home.appendingPathComponent("Library/Containers/\(id)/Data/Library/Cookies/Cookies.binarycookies")
        if FileManager.default.fileExists(atPath: container.path) || testRoot != nil || id != "com.apple.Safari" { return container }
        return home.appendingPathComponent("Library/Cookies/Cookies.binarycookies")
    }

    struct BinaryCookie {
        var domain: String, name: String, path: String, value: String
        var flags: UInt32
        var expires: Double   // unix seconds
        var expired: Bool { expires <= Date().timeIntervalSince1970 }
    }

    /// Cookies.binarycookies: "cook", big-endian page count and sizes, then pages of
    /// little-endian cookie records (flags 1 = Secure, 4 = HttpOnly; times are Mac
    /// absolute time). Every offset is bounds-checked.
    static func parseBinaryCookies(_ data: Data) throws -> [BinaryCookie] {
        let bytes = [UInt8](data)
        func be32(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        func le32(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        func double(_ at: Int) -> Double? {
            guard at >= 0, at + 8 <= bytes.count else { return nil }
            var raw: UInt64 = 0
            for k in 0..<8 { raw |= UInt64(bytes[at + k]) << (8 * UInt64(k)) }
            return Double(bitPattern: raw)
        }
        func string(_ at: Int, limit: Int) -> String? {
            guard at >= 0, at < limit else { return nil }
            var end = at
            while end < limit, bytes[end] != 0 { end += 1 }
            return String(decoding: bytes[at..<end], as: UTF8.self)
        }
        guard bytes.count >= 8, bytes[0..<4] == [0x63, 0x6F, 0x6F, 0x6B], let pages = be32(4), pages < 100_000 else {
            throw Failure.unreadable
        }
        var sizes: [Int] = []
        for p in 0..<pages {
            guard let size = be32(8 + 4 * p) else { throw Failure.unreadable }
            sizes.append(size)
        }
        var result: [BinaryCookie] = []
        var pageStart = 8 + 4 * pages
        for size in sizes {
            guard size >= 8, size <= bytes.count - pageStart else { throw Failure.unreadable }
            let pageEnd = pageStart + size
            guard let count = le32(pageStart + 4), count >= 0, count < 1_000_000,
                  8 + 4 * count <= size else { throw Failure.unreadable }
            for c in 0..<count {
                guard let offset = le32(pageStart + 8 + 4 * c), offset >= 0, offset <= size - 56 else { continue }
                let start = pageStart + offset
                guard let length = le32(start), length >= 56, length <= pageEnd - start,
                      let flags = le32(start + 8), let domain = le32(start + 16), let name = le32(start + 20),
                      let path = le32(start + 24), let value = le32(start + 28), let expiry = double(start + 40),
                      (0..<length).contains(domain), (0..<length).contains(name),
                      (0..<length).contains(path), (0..<length).contains(value) else { continue }
                let end = start + length
                guard let d = string(start + domain, limit: end), let n = string(start + name, limit: end),
                      let p = string(start + path, limit: end), let v = string(start + value, limit: end) else { continue }
                result.append(BinaryCookie(domain: d, name: n, path: p, value: v, flags: UInt32(truncatingIfNeeded: flags),
                                           expires: expiry + 978_307_200))
            }
            pageStart = pageEnd
        }
        return result
    }

    static func readSafariCookies(_ source: Source) throws -> CookieRead {
        guard !source.needsAccess else { throw Failure.noAccess }
        return try readBinaryCookies(safariCookiesFile(source))
    }

    /// A WebKit cookie jar (Safari's, Orion's).
    static func readBinaryCookies(_ file: URL) throws -> CookieRead {
        let cookies = try parseBinaryCookies(try readData(file))
        var read = CookieRead()
        for cookie in cookies {
            if cookie.expired { read.expired += 1; continue }
            if let made = makeCookie(domain: cookie.domain, name: cookie.name, value: cookie.value, path: cookie.path,
                                     expires: Date(timeIntervalSince1970: min(cookie.expires, 253_402_300_799)),
                                     secure: cookie.flags & 1 != 0, httpOnly: cookie.flags & 4 != 0, sameSite: .none) {
                read.cookies.append(made)
            }
        }
        return read
    }

    // MARK: Settings

    /// What another browser's settings say, in terms of Kite's preferences. Values
    /// Kite has no setting for are kept to be reported ("not imported because…").
    struct ImportedSettings {
        var searchEngine: SearchEngine?
        /// The other browser's engine when Kite doesn't offer it.
        var unknownSearchEngine: String?
        var restoreSession: Bool?
        var showBookmarksBar: Bool?
        var searchSuggestions: Bool?
        /// host → zoom factor (1 = 100 %).
        var siteZoom: [String: Double] = [:]
        // No Kite equivalent (reported):
        var homePage: String?
        var startupPages: [String] = []
        var defaultZoom: Double?
        var downloadFolder: String?

        var isEmpty: Bool {
            searchEngine == nil && unknownSearchEngine == nil && restoreSession == nil && showBookmarksBar == nil
                && searchSuggestions == nil && siteZoom.isEmpty && homePage == nil
                && startupPages.isEmpty && defaultZoom == nil && downloadFolder == nil
        }
    }

    static func searchEngine(matching text: String) -> SearchEngine? {
        let t = text.lowercased()
        if t.contains("duckduckgo") || t == "ddg" { return .duckduckgo }
        if t.contains("search.brave") || t.hasPrefix("brave") { return .brave }
        if t.contains("startpage") { return .startpage }
        if t.contains("kagi") { return .kagi }
        if t.contains("bing") { return .bing }
        if t.contains("google") { return .google }
        return nil
    }

    static func readSettings(_ source: Source) throws -> ImportedSettings {
        switch source.engine {
        case .chromium: return try readChromiumSettings(source)
        case .firefox: return try readFirefoxSettings(source)
        case .safari: return try readSafariSettings(source)
        case .orion, .duckduckgo: return ImportedSettings()
        }
    }

    private static func readChromiumSettings(_ source: Source) throws -> ImportedSettings {
        let data = try readData(source.directory.appendingPathComponent("Preferences"))
        guard let prefs = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
        func value(_ path: String) -> Any? {
            var node: Any? = prefs
            for key in path.split(separator: ".") { node = (node as? [String: Any])?[String(key)] }
            return node
        }
        var settings = ImportedSettings()
        if let engine = value("default_search_provider_data.template_url_data") as? [String: Any] {
            let name = engine["short_name"] as? String ?? ""
            let url = engine["url"] as? String ?? ""
            settings.searchEngine = searchEngine(matching: url) ?? searchEngine(matching: name)
            if settings.searchEngine == nil, !name.isEmpty { settings.unknownSearchEngine = name }
        } else {
            // No choice stored: the browser's built-in default.
            switch source.key {
            case let key where key.hasPrefix("brave"): settings.searchEngine = .brave
            case let key where key.hasPrefix("edge"): settings.searchEngine = .bing
            case let key where key.hasPrefix("chrome") || key == "arc" || key == "chromium": settings.searchEngine = .google
            default: break
            }
        }
        switch (value("session.restore_on_startup") as? NSNumber)?.intValue {
        case 1?: settings.restoreSession = true
        case 4?:
            settings.restoreSession = false
            settings.startupPages = value("session.startup_urls") as? [String] ?? []
        case 5?: settings.restoreSession = false
        default: break
        }
        settings.showBookmarksBar = (value("bookmark_bar.show_on_all_tabs") as? NSNumber)?.boolValue
        settings.searchSuggestions = (value("search.suggest_enabled") as? NSNumber)?.boolValue
        if (value("homepage_is_newtabpage") as? NSNumber)?.boolValue != true, let home = value("homepage") as? String, !home.isEmpty {
            settings.homePage = home
        }
        settings.downloadFolder = value("download.default_directory") as? String
        // Zoom levels are log base 1.2 (Chrome's "zoom level"), per storage partition.
        if let level = (value("partition.default_zoom_level") as? [String: Any])?.values.compactMap({ ($0 as? NSNumber)?.doubleValue }).first,
           level.isFinite, (-20...20).contains(level), abs(level) > 0.001 {
            settings.defaultZoom = pow(1.2, level)
        }
        for partition in (value("partition.per_host_zoom_levels") as? [String: Any] ?? [:]).values {
            for (host, entry) in partition as? [String: Any] ?? [:] {
                let level = (entry as? NSNumber)?.doubleValue ?? ((entry as? [String: Any])?["zoom_level"] as? NSNumber)?.doubleValue
                if let level, level.isFinite, (-20...20).contains(level), abs(level) > 0.001, !host.isEmpty {
                    settings.siteZoom[host] = (pow(1.2, level) * 100).rounded() / 100
                }
            }
        }
        return settings
    }

    /// `user_pref("name", value);` lines of prefs.js (strings, booleans, numbers).
    static func parsePrefsJS(_ text: String) -> [String: Any] {
        var prefs: [String: Any] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("user_pref("), line.hasSuffix(");") else { continue }
            let inner = String(line.dropFirst("user_pref(".count).dropLast(2))
            // The value after the first top-level comma; JSON parses both halves.
            guard let data = "[\(inner)]".data(using: .utf8),
                  let pair = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [Any],
                  pair.count == 2, let name = pair[0] as? String else { continue }
            prefs[name] = pair[1]
        }
        return prefs
    }

    private static func readFirefoxSettings(_ source: Source) throws -> ImportedSettings {
        let text = String(decoding: try readData(source.directory.appendingPathComponent("prefs.js")), as: UTF8.self)
        let prefs = parsePrefsJS(text)
        var settings = ImportedSettings()
        switch (prefs["browser.startup.page"] as? NSNumber)?.intValue {
        case 3?: settings.restoreSession = true
        case 0?, 1?: settings.restoreSession = false
        default: break
        }
        if let home = prefs["browser.startup.homepage"] as? String, home.hasPrefix("http") {
            settings.homePage = home.components(separatedBy: "|").first
        }
        switch prefs["browser.toolbars.bookmarks.visibility"] as? String {
        case "always"?: settings.showBookmarksBar = true
        case "never"?, "newtab"?: settings.showBookmarksBar = false
        default: break
        }
        settings.searchSuggestions = (prefs["browser.search.suggest.enabled"] as? NSNumber)?.boolValue
        settings.downloadFolder = prefs["browser.download.dir"] as? String
        // Default engine: search.json.mozlz4 (metaData.defaultEngineId, or the older metaData.current).
        if let compressed = try? Data(contentsOf: source.directory.appendingPathComponent("search.json.mozlz4")),
           let raw = ImportCrypto.mozLZ4(compressed),
           let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let meta = json["metaData"] as? [String: Any] {
            let id = (meta["defaultEngineId"] as? String) ?? (meta["current"] as? String) ?? ""
            let engines = json["engines"] as? [[String: Any]] ?? []
            let name = engines.first { ($0["id"] as? String) == id || ($0["_name"] as? String) == id }?["_name"] as? String ?? id
            if !id.isEmpty || !name.isEmpty {
                settings.searchEngine = searchEngine(matching: id) ?? searchEngine(matching: name)
                if settings.searchEngine == nil, !name.isEmpty { settings.unknownSearchEngine = name }
            }
        }
        return settings
    }

    private static func readSafariSettings(_ source: Source) throws -> ImportedSettings {
        guard !source.needsAccess else { throw Failure.noAccess }
        let id = source.bundleIDs.first ?? "com.apple.Safari"
        let container = home.appendingPathComponent("Library/Containers/\(id)/Data/Library/Preferences/\(id).plist")
        let legacy = home.appendingPathComponent("Library/Preferences/\(id).plist")
        let file = FileManager.default.fileExists(atPath: container.path) ? container : legacy
        guard let plist = try PropertyListSerialization.propertyList(from: try readData(file), format: nil) as? [String: Any] else {
            throw Failure.unreadable
        }
        var settings = ImportedSettings()
        if let name = plist["SearchProviderShortName"] as? String ?? plist["SearchProviderIdentifier"] as? String {
            settings.searchEngine = searchEngine(matching: name)
            if settings.searchEngine == nil { settings.unknownSearchEngine = name }
        }
        settings.restoreSession = (plist["AlwaysRestoreSessionAtLaunch"] as? NSNumber)?.boolValue
        settings.showBookmarksBar = (plist["ShowFavoritesBar-v2"] as? NSNumber)?.boolValue
        settings.searchSuggestions = (plist["SuppressSearchSuggestions"] as? NSNumber).map { !$0.boolValue }
        if let home = plist["HomePage"] as? String, !home.isEmpty { settings.homePage = home }
        settings.downloadFolder = plist["DownloadsPath"] as? String
        return settings
    }
}
