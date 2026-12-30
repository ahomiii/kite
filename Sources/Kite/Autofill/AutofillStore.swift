import Foundation
@preconcurrency import LocalAuthentication

/// A postal address with contact details, as the user saved it.
struct SavedAddress: Codable, Equatable {
    var id = UUID()
    var given = "", family = "", company = "", street = "", city = "", region = "", postal = "", country = "", phone = "", email = ""

    /// Where the family name comes first.
    private static let familyFirst: Set<String> = ["HU", "JP", "CN", "TW", "KR", "VN"]

    var name: String {
        (Self.familyFirst.contains(country) ? [family, given] : [given, family]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A form's single name field, split the way the country writes names.
    mutating func setName(_ name: String) {
        var words = name.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 1 else { given = words.first ?? ""; family = ""; return }
        family = Self.familyFirst.contains(country) ? words.removeFirst() : words.removeLast()
        given = words.joined(separator: " ")
    }

    var summary: String { [street.replacingOccurrences(of: "\n", with: ", "), [postal, city].filter { !$0.isEmpty }.joined(separator: " ")].filter { !$0.isEmpty }.joined(separator: ", ") }

    /// Enough to be worth saving.
    var isComplete: Bool { !name.isEmpty && !street.isEmpty && !city.isEmpty }

    func isSamePlace(as other: SavedAddress) -> Bool {
        let key = { (a: SavedAddress) in (a.name + a.street + a.postal).lowercased().filter { $0.isLetter || $0.isNumber } }
        return key(self) == key(other)
    }

    /// Keys of `init(fields:)`, the settings page and the page script.
    static let keys: [(String, WritableKeyPath<SavedAddress, String>)] = [
        ("given", \.given), ("family", \.family), ("org", \.company), ("street", \.street), ("city", \.city),
        ("region", \.region), ("postal", \.postal), ("country", \.country), ("tel", \.phone), ("email", \.email)]

    init(id: UUID = UUID(), fields: [String: Any]) {
        self.id = id
        for (key, path) in Self.keys {
            self[keyPath: path] = String((fields[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        }
    }

    var fields: [String: String] {
        var out = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0.0, self[keyPath: $0.1]) })
        out["name"] = name
        return out
    }
}

/// A payment card without its number, which only lives in the keychain. The security code is never stored.
struct SavedCard: Codable, Equatable {
    var id = UUID()
    var name = ""
    var last4 = ""
    var network = ""
    /// 0: unknown.
    var month = 0, year = 0

    var title: String { "\(network) •••• \(last4)" }
    var expiry: String { month == 0 || year == 0 ? "" : String(format: "%02d/%02d", month, year % 100) }

    static func digits(_ text: String) -> String { text.filter { $0.isASCII && $0.isNumber } }

    /// A plausible card number (length and check digit).
    static func isValid(_ number: String) -> Bool {
        guard (12...19).contains(number.count), Set(number).count > 1 else { return false }
        let sum = number.reversed().enumerated().reduce(0) { total, item in
            let digit = item.element.wholeNumberValue ?? 0
            return total + (item.offset % 2 == 0 ? digit : digit * 2 > 9 ? digit * 2 - 9 : digit * 2)
        }
        return sum % 10 == 0
    }

    static func network(of number: String) -> String {
        let two = Int(number.prefix(2)) ?? 0, four = Int(number.prefix(4)) ?? 0
        switch true {
        case number.hasPrefix("4"): return "Visa"
        case (51...55).contains(two), (2221...2720).contains(four): return "Mastercard"
        case two == 34, two == 37: return "American Express"
        case two == 35: return "JCB"
        case two == 36, two == 38, two == 30: return "Diners Club"
        case four == 6011, two == 65, (6440...6499).contains(four): return "Discover"
        case two == 62: return "UnionPay"
        case two == 50, (56...69).contains(two): return "Maestro"
        default: return "Card"
        }
    }
}

/// Autofill settings (UserDefaults, `autofill.*`), both on by default.
@MainActor
enum AutofillSettings {
    static let keys = ["addresses", "cards"]
    static func value(_ key: String) -> Bool { UserDefaults.standard.object(forKey: "autofill." + key) as? Bool ?? true }
    static func set(_ key: String, _ value: Bool) { if keys.contains(key) { UserDefaults.standard.set(value, forKey: "autofill." + key) } }
}

/// Saved addresses and cards of this profile: `autofill.json` (this user only), with the card
/// numbers in the keychain, protected like saved passwords (Passwords/PasswordStore.swift).
@MainActor
final class AutofillStore {
    static let shared = AutofillStore()

    private struct File: Codable {
        var addresses: [SavedAddress] = []
        var cards: [SavedCard] = []
    }
    private static let fileName = "autofill.json"
    private let url = AppPaths.support.appendingPathComponent(fileName)
    private var file = File()
    private var canWrite = true
    private let secrets: CredentialBackend

    var addresses: [SavedAddress] { file.addresses }
    var cards: [SavedCard] { file.cards }

    nonisolated private static func keychain(_ group: String?) -> KeychainBackend {
        KeychainBackend(accessGroup: group, creator: 0x4B69_4364, label: "Kite payment card")   // 'KiCd'
    }

    nonisolated private static func key(_ id: UUID) -> Login {
        Login(origin: SiteOrigin(scheme: "https", host: "cards.kite.invalid", port: 0)!, username: id.uuidString)
    }

    private init() {
        guard !PasswordStore.shared.isMemory else { secrets = MemoryBackend(); return }
        secrets = Self.keychain(KeychainBackend.signedAccessGroup)
        do {
            let data = try Data(contentsOf: url)
            do { file = try JSONDecoder().decode(File.self, from: data) }
            catch {
                let backup = url.appendingPathExtension("damaged-" + UUID().uuidString)
                try FileManager.default.moveItem(at: url, to: backup)
            }
        } catch CocoaError.fileReadNoSuchFile { return }
        catch { canWrite = false }
    }

    @discardableResult
    private func write() -> Bool {
        guard canWrite else { return false }
        guard !PasswordStore.shared.isMemory else { return true }
        guard let data = try? JSONEncoder().encode(file), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    // MARK: Addresses

    /// Adds the address or replaces the one with its id.
    @discardableResult
    func save(_ address: SavedAddress) -> Bool {
        let before = file.addresses
        if let index = file.addresses.firstIndex(where: { $0.id == address.id }) { file.addresses[index] = address } else { file.addresses.append(address) }
        guard write() else { file.addresses = before; return false }
        return true
    }

    func deleteAddress(_ id: UUID) {
        let before = file.addresses
        file.addresses.removeAll { $0.id == id }
        if !write() { file.addresses = before }
    }

    // MARK: Cards

    /// Adds the card or replaces the one with its id. `number` nil keeps the stored number.
    func save(_ card: SavedCard, number: String?, _ done: @escaping @MainActor (Bool) -> Void) {
        let old = file.cards.firstIndex { $0.id == card.id }
        guard let number else {
            guard let old else { done(false); return }
            let previous = file.cards[old]
            file.cards[old] = card
            guard write() else { file.cards[old] = previous; done(false); return }
            done(true)
            return
        }
        // A new number is a new keychain item: replacing a protected one would ask for Touch ID.
        var card = card
        let replaced = old.map { _ in card.id }
        card.id = UUID()
        card.last4 = String(number.suffix(4))
        card.network = SavedCard.network(of: number)
        let secrets = secrets, key = Self.key(card.id), saved = card
        PasswordStore.shared.queue.async {
            let ok = secrets.write(key, password: number, context: nil)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard ok else { done(false); return }
                    // The old number is deleted only once the metadata naming the new one is
                    // on disk; if that write fails, the old card stays and the new item goes.
                    let before = self.file.cards
                    let index = replaced.flatMap { id in self.file.cards.firstIndex(where: { $0.id == id }) }
                    if let index { self.file.cards[index] = saved } else { self.file.cards.append(saved) }
                    guard self.write() else {
                        self.file.cards = before
                        self.forget([saved.id])
                        done(false)
                        return
                    }
                    if index != nil, let replaced { self.forget([replaced]) }
                    done(true)
                }
            }
        }
    }

    func deleteCard(_ id: UUID) {
        let before = file.cards
        file.cards.removeAll { $0.id == id }
        guard write() else { file.cards = before; return }
        forget([id])
    }

    private func forget(_ ids: [UUID]) {
        let secrets = secrets
        PasswordStore.shared.queue.async { for id in ids { _ = secrets.delete(Self.key(id), context: nil) } }
    }

    func number(of card: SavedCard, context: LAContext?, _ done: @escaping @MainActor (String?) -> Void) {
        let secrets = secrets, key = Self.key(card.id)
        PasswordStore.shared.queue.async {
            let number = secrets.read(key, context: context)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(number) } }
        }
    }

    /// One-time migration for payment cards saved under `.biometryAny` by older Kite builds.
    nonisolated static func migrateCardsFromBiometricACL(context: LAContext) {
        guard let group = KeychainBackend.signedAccessGroup else { return }
        _ = keychain(group).migrateFromBiometricACL(context: context)
    }

    /// A profile is being deleted: its card numbers leave the keychain with it.
    static func forgetCards(in folder: URL) {
        guard !PasswordStore.shared.isMemory, let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return }
        shared.forget(file.cards.map(\.id))
    }

    // MARK: Countries

    /// ISO code of a country a form named ("HU", "Hungary", "Magyarország").
    static func countryCode(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count == 2 { return text.uppercased() }
        let locales = [Locale(identifier: "en"), .current, Locale(identifier: "hu")]
        return codes.first { code in
            locales.contains { $0.localizedString(forRegionCode: code)?.localizedCaseInsensitiveCompare(text) == .orderedSame }
        } ?? ""
    }

    /// Countries and territories (two-letter codes).
    static let codes = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
}
