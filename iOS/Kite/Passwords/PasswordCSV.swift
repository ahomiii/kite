import Foundation

/// Passwords in and out as CSV, ported from the Mac (Sources/Kite/Passwords/PasswordsPage.swift,
/// docs/passwords.md): export writes Chrome's format, which every other password manager
/// imports; import reads the exports of Chrome, Safari / Passwords, 1Password, Firefox and
/// Bitwarden by their header names, and never overwrites a saved login.
@MainActor
enum PasswordCSV {
    // MARK: Files

    /// The temporary folders an export is written to (`tmp/KiteExport-<uuid>/Kite Passwords.csv`).
    nonisolated static let exportFolderPrefix = "KiteExport-"

    /// Removes export folders an earlier run left behind (it ended before the share sheet
    /// closed): at launch, off the main thread, a few seconds in.
    /// Only folders made before `launched` (an export of this run may already be open).
    nonisolated static func removeLeftoverExports(madeBefore launched: Date, in temporary: URL = FileManager.default.temporaryDirectory) {
        let manager = FileManager.default
        guard let items = try? manager.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for item in items where item.lastPathComponent.hasPrefix(exportFolderPrefix) {
            let made = (try? item.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if made < launched { try? manager.removeItem(at: item) }
        }
    }

    /// The largest file an import reads (a CSV of 100,000 logins is about 15 MB).
    nonisolated static let maxImportBytes = 20 << 20

    enum FileError: Error { case tooLarge, unreadable }

    /// An import file's text: refused before reading when larger than `maxImportBytes`.
    nonisolated static func readImport(_ url: URL) -> Result<String, FileError> {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            ?? ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int)
        guard let size, size <= maxImportBytes else { return .failure(size == nil ? .unreadable : .tooLarge) }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return .failure(.unreadable) }
        return .success(text)
    }

    // MARK: Export

    static func csv(_ logins: [Login], _ secrets: [Login: String]) -> String {
        var csv = "name,url,username,password,note\n"
        for login in logins {
            guard let password = secrets[login] else { continue }
            // Name, URL and username are neutralized against spreadsheet formulas; the
            // password is written exactly as saved, or importing the file elsewhere
            // would store a different password.
            csv += [neutralized(login.origin.display), login.origin.string + "/", neutralized(login.username), password, ""]
                .map(field).joined(separator: ",") + "\n"
        }
        return csv
    }

    /// CSV injection: a cell starting with = + - @ (or tab/CR) is a formula in
    /// Excel/Numbers/Sheets; a leading ' makes it plain text.
    static func neutralized(_ value: String) -> String {
        guard let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return value }
        return "'" + value
    }

    private static func field(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Every saved login with its password, or nil when the keychain didn't give them all.
    static func export(store: PasswordStore = .shared, _ done: @escaping @MainActor (String?, Int) -> Void) {
        store.whenLoaded {
            guard store.loaded else { done(nil, 0); return }
            let logins = store.logins
            store.passwords(for: logins) { secrets in
                let complete = logins.allSatisfy { secrets[$0] != nil }
                done(complete ? csv(logins, secrets) : nil, logins.count)
            }
        }
    }

    // MARK: Import

    struct Report: Equatable {
        var added = 0
        /// Couldn't be written to the keychain.
        var failed = 0
        /// Saved already, with the same password.
        var skipped = 0
        /// Saved already with another password: kept as it was.
        var conflicts = 0
        /// Rows without a password or a website address (android://…).
        var errors = 0
    }

    enum ImportError: Error { case unrecognized, unavailable }

    /// Columns by header name: Chrome/Brave/Edge/Arc `name,url,username,password,note`;
    /// Safari `Title,URL,Username,Password,Notes,OTPAuth`; 1Password `Title,Url,Username,Password,…`;
    /// Firefox `url,username,password,…`; Bitwarden `…,login_uri,login_username,login_password,…`.
    static func entries(_ text: String) -> Result<(entries: [Login: String], errors: Int), ImportError> {
        let rows = parse(text)
        guard let header = rows.first?.map({ $0.lowercased().trimmingCharacters(in: .whitespaces) }) else { return .success(([:], 1)) }
        func column(_ names: [String]) -> Int? { names.lazy.compactMap { header.firstIndex(of: $0) }.first }
        guard let urlIndex = column(["url", "login_uri", "website", "web site", "login url", "hostname", "origin"]),
              let passwordIndex = column(["password", "login_password"]) else { return .failure(.unrecognized) }
        let userIndex = column(["username", "login_username", "user name", "login", "email", "login name"])
        var entries: [Login: String] = [:]
        var errors = 0
        for row in rows.dropFirst() where !(row.count == 1 && row[0].isEmpty) {
            func value(_ index: Int?) -> String { index.flatMap { $0 < row.count ? row[$0] : nil } ?? "" }
            let password = value(passwordIndex)
            guard !password.isEmpty, let origin = SiteOrigin(string: value(urlIndex)) else { errors += 1; continue }
            entries[Login(origin: origin, username: value(userIndex).trimmingCharacters(in: .whitespaces))] = password
        }
        return .success((entries, errors))
    }

    static func importCSV(_ text: String, into store: PasswordStore = .shared, _ done: @escaping @MainActor (Result<Report, ImportError>) -> Void) {
        let parsed: (entries: [Login: String], errors: Int)
        switch entries(text) {
        case .failure(let error): done(.failure(error)); return
        case .success(let value): parsed = value
        }
        store.whenLoaded {
            guard store.loaded else { done(.failure(.unavailable)); return }
            // Existing logins are kept: identical ones are skipped, different ones reported.
            let existing = parsed.entries.keys.filter { store.logins.contains($0) }
            store.passwords(for: existing) { secrets in
                var add: [(Login, String)] = []
                var report = Report(errors: parsed.errors)
                for (login, password) in parsed.entries {
                    if let current = secrets[login] { if current == password { report.skipped += 1 } else { report.conflicts += 1 } }
                    else if existing.contains(login) { report.conflicts += 1 }
                    else { add.append((login, password)) }
                }
                if add.isEmpty { done(.success(report)); return }
                store.save(add) { _ in
                    // Only what the keychain really holds now counts as added.
                    report.added = add.filter { store.logins.contains($0.0) }.count
                    report.failed = add.count - report.added
                    done(.success(report))
                }
            }
        }
    }

    /// RFC 4180: quoted fields, doubled quotes, CRLF or LF, BOM.
    nonisolated static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false, iterator = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        func next() -> Unicode.Scalar? { if let p = pending { pending = nil; return p }; return iterator.next() }
        while let c = next() {
            if quoted {
                if c == "\"" {
                    if let n = next() { if n == "\"" { field.unicodeScalars.append("\"") } else { quoted = false; pending = n } }
                    else { quoted = false }
                } else { field.unicodeScalars.append(c) }
                continue
            }
            switch c {
            case "\"": quoted = true
            case ",": row.append(field); field = ""
            case "\r": break
            case "\n": row.append(field); rows.append(row); row = []; field = ""
            case "\u{FEFF}": break
            default: field.unicodeScalars.append(c)
            }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }
}
