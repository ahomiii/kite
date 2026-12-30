import AppKit
import UniformTypeIdentifiers
import WebKit

/// `passwords.*` commands of Settings ▸ Passwords & autofill (reached through the
/// InternalPages bridge, which only accepts kite:// frames). Passwords are only
/// returned or copied after `PasswordManager.authenticate`.
@MainActor
enum PasswordsPage {
    typealias Reply = @MainActor (Any?, String?) -> Void

    /// `webView`: the settings page asking (its authentication grace period
    /// is its own).
    static func handle(_ cmd: String, _ args: [String: Any], webView: WKWebView?, reply: @escaping Reply) {
        // Every command works on the current list (it reloads after each change).
        PasswordStore.shared.whenLoaded { perform(cmd, args, webView: webView, reply: reply) }
    }

    private static func perform(_ cmd: String, _ args: [String: Any], webView: WKWebView?, reply: @escaping Reply) {
        let store = PasswordStore.shared
        let str = { (key: String) in args[key] as? String ?? "" }
        let login = Login(id: str("id")).flatMap { id in store.logins.first { $0 == id } }
        switch cmd {
        case "passwords.list":
            store.whenLoaded { store.keychainActions { reply(list(canCopyLegacy: $0, canUnlock: $1), nil) } }

        case "passwords.icons":
            // Only icons Kite already has from visits: listing logins never contacts their sites.
            var icons: [String: String] = [:]
            for login in store.logins where icons[login.origin.display] == nil {
                let hosts = [login.origin.display, "www." + login.origin.site, login.origin.site]
                if let image = hosts.lazy.compactMap({ FaviconStore.shared.cachedIcon(for: URL(string: "https://" + $0)) }).first {
                    icons[login.origin.display] = OnboardingSession.png(image, size: 16)
                }
            }
            reply(icons, nil)

        case "passwords.copyLegacy", "passwords.unlockLegacy":
            let copy = cmd == "passwords.copyLegacy"
            guard copy == store.usesProtectedGroup, !AppDelegate.isBackground, let webView else { reply(nil, "unavailable"); return }
            func isCurrentPage() -> Bool {
                guard let (controller, tab) = PasswordManager.locate(webView) else { return false }
                return controller.model.selectedTab === tab && webView.window?.isKeyWindow == true &&
                    Settings.isSettings(webView.url)
            }
            guard isCurrentPage() else { reply(nil, "unavailable"); return }
            let reason = copy ? "copy your older Kite logins into Touch ID protection" : "unlock your saved Kite logins"
            PasswordManager.shared.authenticateLogin(reason) { ok, context in
                guard ok, let context, isCurrentPage() else { reply(nil, "auth"); return }
                if copy {
                    store.copyLegacyLogins(context: context) { copied, failed in reply(["copied": copied, "locked": failed], nil) }
                } else {
                    store.unlockLegacyLogins { unlocked, remaining in reply(["unlocked": unlocked, "remaining": remaining], nil) }
                }
            }

        case "passwords.reveal", "passwords.copy":
            guard let login else { reply(nil, "not found"); return }
            PasswordManager.shared.authenticate("show your saved password", for: webView) { ok in
                guard ok else { reply(nil, "auth"); return }
                store.password(for: login, context: PasswordManager.shared.managerContext(for: webView)) { password in
                    guard let password else { reply(nil, "keychain"); return }
                    if cmd == "passwords.copy" { copy(password); reply(true, nil) } else { reply(password, nil) }
                }
            }

        case "passwords.update", "passwords.add":
            let origin = SiteOrigin(string: str("url")) ?? login?.origin
            guard let origin, cmd == "passwords.add" || login != nil else { reply(nil, "invalid site"); return }
            let username = str("username").trimmingCharacters(in: .whitespacesAndNewlines)
            let newPassword = args["password"] as? String
            let target = Login(origin: origin, username: username)
            if target != login, store.logins.contains(target) { reply(nil, "exists"); return }
            let write = { (password: String) in
                store.save([(target, password)], replacing: login, context: PasswordManager.shared.managerContext(for: webView)) { ok in reply(ok ? true : nil, ok ? nil : "keychain") }
            }
            if cmd == "passwords.add" {
                guard let newPassword, !newPassword.isEmpty else { reply(nil, "empty password"); return }
                write(newPassword)
                return
            }
            PasswordManager.shared.authenticate("edit your saved password", for: webView) { ok in
                guard ok, let login else { reply(nil, "auth"); return }
                if let newPassword, !newPassword.isEmpty { write(newPassword); return }
                store.password(for: login, context: PasswordManager.shared.managerContext(for: webView)) { old in if let old { write(old) } else { reply(nil, "keychain") } }
            }

        case "passwords.delete":
            guard let login else { reply(nil, "not found"); return }
            PasswordManager.shared.authenticate("delete your saved password", for: webView) { ok in
                guard ok else { reply(nil, "auth"); return }
                store.delete(login) { reply($0, nil) }
            }

        case "passwords.never.remove":
            store.setNeverSave(str("origin"), false)
            reply(true, nil)

        case "passwords.settings.set":
            let key = str("key"), value = args["value"] as? Bool ?? false
            guard PasswordSettings.keys.contains(key) else { reply(nil, "unknown setting"); return }
            // Settings that weaken the protection need the user: turning "require
            // authentication" off always asks (even though it is what skips asking);
            // the fill settings ask like revealing a password does.
            let weakens = (key == "requireAuth" && !value) || ((key == "autofillOnLoad" || key == "privateAutofill") && value)
            guard weakens else { PasswordSettings.set(key, value); reply(true, nil); return }
            PasswordManager.shared.authenticate("change your password settings", for: webView, force: key == "requireAuth") { ok in
                guard ok else { reply(nil, "auth"); return }
                PasswordSettings.set(key, value)
                reply(true, nil)
            }

        case "passwords.generate":
            reply(PasswordStore.generatePassword(), nil)

        case "passwords.export":
            exportCSV(webView: webView, reply: reply)

        case "passwords.import":
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.commaSeparatedText, .plainText]
            panel.message = "Choose a CSV file exported from Chrome, Brave, Edge, Safari, Arc, Firefox, Bitwarden or 1Password."
            guard panel.runModal() == .OK, let url = panel.url,
                  let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
            else { reply(nil, nil); return }
            importCSV(text, reply: reply)

        default:
            reply(nil, "unknown command")
        }
    }

    private static func list(canCopyLegacy: Bool, canUnlock: Bool) -> [String: Any] {
        let store = PasswordStore.shared
        let items: [[String: Any]] = store.logins.map { login in
            var row: [String: Any] = ["id": login.id, "origin": login.origin.string, "host": login.origin.display,
                                      "site": login.origin.site, "username": login.username,
                                      "secure": login.origin.scheme == "https", "uses": store.timesUsed(login)]
            if let date = login.created { row["created"] = date.timeIntervalSince1970 * 1000 }
            if let date = login.modified { row["modified"] = date.timeIntervalSince1970 * 1000 }
            if let date = store.lastUsed(login) { row["used"] = date.timeIntervalSince1970 * 1000 }
            return row
        }
        var settings: [String: Any] = [:]
        for key in PasswordSettings.keys { settings[key] = PasswordSettings.value(key) }
        return ["items": items, "never": store.neverSaved, "settings": settings,
                "canUnlock": canUnlock, "biometricItems": store.usesBiometricItems, "canCopyLegacy": canCopyLegacy, "store": store.isMemory ? "memory" : "keychain"]
    }

    /// Copies as "concealed" (clipboard managers skip it) and clears it after 60 s
    /// unless something else was copied meanwhile.
    private static func copy(_ password: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(password, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let change = board.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            if board.changeCount == change { board.clearContents() }
        }
    }

    // MARK: Export

    private static func exportCSV(webView: WKWebView?, reply: @escaping Reply) {
        let alert = NSAlert()
        alert.messageText = "Export passwords?"
        alert.informativeText = "Your passwords will be saved in a plain-text CSV file. Anyone who can open the file can read them. Delete it when you no longer need it."
        alert.addButton(withTitle: "Export…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { reply(false, nil); return }
        PasswordManager.shared.authenticate("export your saved passwords", for: webView) { ok in
            guard ok else { reply(nil, "auth"); return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Kite Passwords.csv"
            panel.allowedContentTypes = [.commaSeparatedText]
            guard panel.runModal() == .OK, let url = panel.url else { reply(false, nil); return }
            let logins = PasswordStore.shared.logins
            PasswordStore.shared.passwords(for: logins, context: PasswordManager.shared.managerContext(for: webView)) { secrets in
                guard secrets.count == logins.count else { reply(nil, "keychain"); return }
                let csv = csv(logins, secrets)
                let created = FileManager.default.createFile(atPath: url.path, contents: Data(csv.utf8),
                                                             attributes: [.posixPermissions: 0o600])
                reply(created ? logins.count : nil, created ? nil : "write failed")
            }
        }
    }

    /// Chrome's format, which every other password manager imports.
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

    // MARK: Import

    /// Reads any of the common CSV exports by header name:
    /// Chrome/Brave/Edge/Arc `name,url,username,password,note`; Safari
    /// `Title,URL,Username,Password,Notes,OTPAuth`; 1Password `Title,Url,Username,Password,…`;
    /// Firefox `url,username,password,…`; Bitwarden `…,login_uri,login_username,login_password,…`.
    static func importCSV(_ text: String, reply: @escaping Reply) {
        let rows = parseCSV(text)
        guard let header = rows.first?.map({ $0.lowercased().trimmingCharacters(in: .whitespaces) }) else {
            reply(["added": 0, "skipped": 0, "conflicts": 0, "errors": 1], nil); return
        }
        func column(_ names: [String]) -> Int? { names.lazy.compactMap { header.firstIndex(of: $0) }.first }
        guard let urlIndex = column(["url", "login_uri", "website", "web site", "login url", "hostname", "origin"]),
              let passwordIndex = column(["password", "login_password"]) else {
            reply(nil, "Unrecognized CSV: it needs url and password columns."); return
        }
        let userIndex = column(["username", "login_username", "user name", "login", "email", "login name"])
        var entries: [Login: String] = [:]
        var errors = 0
        for row in rows.dropFirst() where !(row.count == 1 && row[0].isEmpty) {
            func value(_ index: Int?) -> String { index.flatMap { $0 < row.count ? row[$0] : nil } ?? "" }
            let password = value(passwordIndex)
            guard !password.isEmpty, let origin = SiteOrigin(string: value(urlIndex)) else { errors += 1; continue }
            entries[Login(origin: origin, username: value(userIndex).trimmingCharacters(in: .whitespaces))] = password
        }
        let store = PasswordStore.shared
        store.whenLoaded {
            guard store.loaded else { reply(nil, "Unlock the keychain and try importing again."); return }
            // Existing logins are kept: identical ones are skipped, different ones reported.
            let existing = entries.keys.filter { store.logins.contains($0) }
            store.passwords(for: existing) { secrets in
                var add: [(Login, String)] = []
                var skipped = 0, conflicts = 0
                for (login, password) in entries {
                    if let current = secrets[login] { if current == password { skipped += 1 } else { conflicts += 1 } }
                    else if existing.contains(login) { conflicts += 1 }
                    else { add.append((login, password)) }
                }
                var result: [String: Any] = ["added": 0, "failed": 0, "skipped": skipped, "conflicts": conflicts, "errors": errors]
                if add.isEmpty { reply(result, nil); return }
                store.save(add) { _ in
                    // Only what the Keychain really holds now counts as added.
                    let added = add.filter { store.logins.contains($0.0) }.count
                    result["added"] = added
                    result["failed"] = add.count - added
                    reply(result, nil)
                }
            }
        }
    }

    /// RFC 4180: quoted fields, doubled quotes, CRLF or LF, BOM.
    static func parseCSV(_ text: String) -> [[String]] {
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
