import Foundation
import CommonCrypto
import CryptoKit

/// Decrypts what other browsers keep encrypted on disk (decrypt only; nothing
/// here can write another browser's data). CommonCrypto + CryptoKit, no
/// dependencies.
///
/// * Chromium on macOS: `v10` + AES-128-CBC, key = PBKDF2-HMAC-SHA1(the
///   browser's "… Safe Storage" Keychain password, "saltysalt", 1003, 16 bytes),
///   IV = 16 spaces, PKCS#7.
/// * Firefox (NSS key4.db): PBES2 (PBKDF2-HMAC-SHA256 + AES-256-CBC) or the
///   legacy pbeWithSha1AndTripleDES-CBC; logins.json values are DER
///   `{keyId, {des-ede3-cbc | aes256-cbc, iv}, ciphertext}`.
enum ImportCrypto {
    // MARK: Chromium

    static func chromiumKey(safeStoragePassword: Data) -> Data? {
        pbkdf2(password: safeStoragePassword, salt: Data("saltysalt".utf8), rounds: 1003, length: 16,
               prf: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1))
    }

    /// Plaintext of a Chromium `encrypted_value` / `password_value`. Values
    /// without a `v1x` prefix are returned as is (very old, unencrypted rows); other
    /// versions (Chrome 15x's `v11`, whose key isn't the Safe Storage one) are nil,
    /// never their ciphertext taken for the value.
    static func chromiumDecrypt(_ blob: Data, key: Data) -> Data? {
        guard blob.count >= 3 else { return blob.isEmpty ? Data() : nil }
        let prefix = [UInt8](blob.prefix(3))
        guard prefix[0] == UInt8(ascii: "v"), prefix[1] == UInt8(ascii: "1"), (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(prefix[2]) else { return blob }
        guard prefix[2] == UInt8(ascii: "0") else { return nil }
        return cbc(CCAlgorithm(kCCAlgorithmAES), Data(blob.dropFirst(3)), key: key,
                   iv: Data(repeating: 0x20, count: 16), padding: true)
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    // MARK: Firefox / NSS

    enum NSSResult {
        case keys([Data: Data])     // CKA_ID → key
        case wrongPassword          // a primary password is set (or the one given is wrong)
        case unsupported            // key3.db or an unknown scheme
    }

    /// The login keys of a key4.db (as `metaData`/`nssPrivate` rows read from a copy).
    static func nssKeys(globalSalt: Data, passwordCheck: Data, privateKeys: [(a11: Data, a102: Data)],
                        primaryPassword: String) -> NSSResult {
        let password = Data(primaryPassword.utf8)
        guard let check = DER.parse(passwordCheck) else { return .unsupported }
        guard let plain = decryptPBE(check, globalSalt: globalSalt, password: password) else {
            return isSupportedPBE(check) ? .wrongPassword : .unsupported
        }
        guard plain.starts(with: Data("password-check".utf8)) else { return .wrongPassword }
        var keys: [Data: Data] = [:]
        for row in privateKeys {
            guard let der = DER.parse(row.a11), let key = decryptPBE(der, globalSalt: globalSalt, password: password) else { continue }
            keys[row.a102] = key
        }
        return keys.isEmpty ? .unsupported : .keys(keys)
    }

    private static let pbes2 = "1.2.840.113549.1.5.13"
    private static let pbkdf2OID = "1.2.840.113549.1.5.12"
    private static let sha1With3DES = "1.2.840.113549.1.12.5.1.3"
    private static let hmacSHA1 = "1.2.840.113549.2.7"
    private static let aes256CBC = "2.16.840.1.101.3.4.1.42"
    private static let desEDE3CBC = "1.2.840.113549.3.7"

    private static func isSupportedPBE(_ der: DER) -> Bool {
        let oid = der[0]?[0]?.oid
        return oid == pbes2 || oid == sha1With3DES
    }

    /// `SEQUENCE { AlgorithmIdentifier, OCTET STRING ciphertext }` from key4.db.
    static func decryptPBE(_ der: DER, globalSalt: Data, password: Data) -> Data? {
        guard let algorithm = der[0], let cipher = der[1]?.content else { return nil }
        let hp = Data(Insecure.SHA1.hash(data: globalSalt + password))
        switch algorithm[0]?.oid {
        case pbes2?:
            // params: { { pbkdf2, { salt, iterations, keyLength?, prf? } }, { aes256-cbc, iv } }
            guard let kdf = algorithm[1]?[0], kdf[0]?.oid == pbkdf2OID, let kdfParams = kdf[1],
                  let salt = kdfParams[0]?.content, let rounds = kdfParams[1]?.integer, rounds > 0,
                  let scheme = algorithm[1]?[1], scheme[0]?.oid == aes256CBC, let iv = scheme[1]?.content else { return nil }
            var length = 32
            var prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            for item in kdfParams.children.dropFirst(2) {
                if item.tag == 0x02, let value = item.integer { length = value }
                if item.tag == 0x30, item[0]?.oid == hmacSHA1 { prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) }
            }
            guard length == 32, let key = pbkdf2(password: hp, salt: salt, rounds: rounds, length: length, prf: prf) else { return nil }
            // NSS stores a 14-byte IV; the real one is its DER header (04 0E) + those bytes.
            let fullIV = iv.count == 14 ? Data([0x04, 0x0E]) + iv : iv
            guard fullIV.count == 16, let raw = cbc(CCAlgorithm(kCCAlgorithmAES), cipher, key: key, iv: fullIV, padding: false) else { return nil }
            return stripPKCS7(raw, block: 16) ?? raw
        case sha1With3DES?:
            guard let salt = algorithm[1]?[0]?.content else { return nil }
            let pes = salt + Data(repeating: 0, count: max(0, 20 - salt.count))
            let chp = Data(Insecure.SHA1.hash(data: hp + salt))
            let k1 = hmacSHA1(key: chp, pes + salt)
            let tk = hmacSHA1(key: chp, pes)
            let k2 = hmacSHA1(key: chp, tk + salt)
            let k = k1 + k2
            guard let raw = cbc(CCAlgorithm(kCCAlgorithm3DES), cipher, key: Data(k.prefix(24)), iv: Data(k.suffix(8)), padding: false) else {
                return nil
            }
            return stripPKCS7(raw, block: 8) ?? raw
        default:
            return nil
        }
    }

    /// A logins.json `encryptedUsername` / `encryptedPassword`.
    static func firefoxDecrypt(_ base64: String, keys: [Data: Data]) -> String? {
        guard let data = Data(base64Encoded: base64), let der = DER.parse(data),
              let keyID = der[0]?.content, let scheme = der[1], let iv = scheme[1]?.content,
              let cipher = der[2]?.content, let key = keys[keyID] ?? keys.values.first else { return nil }
        let plain: Data?
        switch scheme[0]?.oid {
        case desEDE3CBC?:
            guard key.count >= 24, iv.count == 8 else { return nil }
            plain = cbc(CCAlgorithm(kCCAlgorithm3DES), cipher, key: Data(key.prefix(24)), iv: iv, padding: false)
                .flatMap { stripPKCS7($0, block: 8) }
        case aes256CBC?:
            guard key.count >= 32, iv.count == 16 else { return nil }
            plain = cbc(CCAlgorithm(kCCAlgorithmAES), cipher, key: Data(key.prefix(32)), iv: iv, padding: false)
                .flatMap { stripPKCS7($0, block: 16) }
        default:
            return nil
        }
        return plain.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: Primitives

    // Byte arrays, not nested `Data.withUnsafeBytes`: every nesting level multiplies the
    // inlined code by Data's four storage forms (`cbc` alone compiled to 59 KB).
    static func pbkdf2(password: Data, salt: Data, rounds: Int, length: Int, prf: CCPseudoRandomAlgorithm) -> Data? {
        guard !password.isEmpty, rounds > 0, rounds <= 10_000_000, length > 0 else { return nil }
        let passwordBytes = [UInt8](password), saltBytes = [UInt8](salt)
        var out = [UInt8](repeating: 0, count: length)
        let status = passwordBytes.withUnsafeBufferPointer { p in
            p.withMemoryRebound(to: CChar.self) { chars in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), chars.baseAddress, passwordBytes.count,
                                     saltBytes, saltBytes.count, prf, UInt32(rounds), &out, length)
            }
        }
        return status == kCCSuccess ? Data(out) : nil
    }

    static func cbc(_ algorithm: CCAlgorithm, _ data: Data, key: Data, iv: Data, padding: Bool) -> Data? {
        let block = algorithm == CCAlgorithm(kCCAlgorithm3DES) ? kCCBlockSize3DES : kCCBlockSizeAES128
        guard !data.isEmpty, data.count % block == 0, iv.count == block else { return nil }
        let input = [UInt8](data), keyBytes = [UInt8](key), ivBytes = [UInt8](iv)
        var out = [UInt8](repeating: 0, count: input.count + block)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), algorithm, padding ? CCOptions(kCCOptionPKCS7Padding) : 0,
                             keyBytes, keyBytes.count, ivBytes, input, input.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(moved))
    }

    static func stripPKCS7(_ data: Data, block: Int) -> Data? {
        guard let last = data.last, last > 0, Int(last) <= block, data.count >= Int(last),
              data.suffix(Int(last)).allSatisfy({ $0 == last }) else { return nil }
        return Data(data.dropLast(Int(last)))
    }

    private static func hmacSHA1(key: Data, _ message: Data) -> Data {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    // MARK: mozlz4 (Firefox's search.json.mozlz4)

    static func mozLZ4(_ data: Data) -> Data? {
        guard data.count >= 12, data.prefix(8) == Data("mozLz40\0".utf8) else { return nil }
        let bytes = [UInt8](data)
        let size = Int(bytes[8]) | Int(bytes[9]) << 8 | Int(bytes[10]) << 16 | Int(bytes[11]) << 24
        guard size > 0, size <= 32 << 20 else { return nil }
        return lz4Block(bytes[12...], size: size)
    }

    /// LZ4 block format decoder (bounds-checked; malformed input returns nil).
    static func lz4Block(_ input: ArraySlice<UInt8>, size: Int) -> Data? {
        var out = [UInt8]()
        out.reserveCapacity(size)
        var i = input.startIndex
        let end = input.endIndex
        func length(_ base: Int) -> Int? {
            var n = base
            guard base == 15 else { return n }
            while true {
                guard i < end else { return nil }
                let byte = Int(input[i]); i += 1
                n += byte
                if byte != 255 { return n }
            }
        }
        while i < end {
            let token = Int(input[i]); i += 1
            guard let literals = length(token >> 4), end - i >= literals, out.count + literals <= size else { return nil }
            out.append(contentsOf: input[i..<(i + literals)])
            i += literals
            if i >= end { break }   // the last sequence has no match
            guard end - i >= 2 else { return nil }
            let offset = Int(input[i]) | Int(input[i + 1]) << 8
            i += 2
            guard offset > 0, offset <= out.count, let extra = length(token & 15) else { return nil }
            let match = extra + 4
            guard out.count + match <= size else { return nil }
            let start = out.count - offset
            for k in 0..<match { out.append(out[start + k]) }
        }
        return out.count == size ? Data(out) : nil
    }
}

/// Minimal DER reader (definite lengths, nesting limited) for NSS structures.
struct DER {
    let tag: UInt8
    let content: Data
    let children: [DER]

    static func parse(_ data: Data) -> DER? {
        let bytes = [UInt8](data)
        var index = 0
        return parse(bytes, &index, depth: 0)
    }

    private static func parse(_ bytes: [UInt8], _ i: inout Int, depth: Int) -> DER? {
        guard depth < 12, i + 2 <= bytes.count else { return nil }
        let tag = bytes[i]
        var length = Int(bytes[i + 1])
        i += 2
        if length & 0x80 != 0 {
            let n = length & 0x7F
            guard n >= 1, n <= 3, i + n <= bytes.count else { return nil }
            length = 0
            for _ in 0..<n { length = length << 8 | Int(bytes[i]); i += 1 }
        }
        guard length <= bytes.count - i else { return nil }
        let body = Array(bytes[i..<(i + length)])
        i += length
        var children: [DER] = []
        if tag & 0x20 != 0 {
            var j = 0
            while j < body.count {
                guard let child = parse(body, &j, depth: depth + 1) else { return nil }
                children.append(child)
            }
        }
        return DER(tag: tag, content: Data(body), children: children)
    }

    subscript(index: Int) -> DER? { children.indices.contains(index) ? children[index] : nil }

    var oid: String? {
        guard tag == 0x06, let first = content.first else { return nil }
        var parts = [Int(first) / 40, Int(first) % 40]
        var value = 0
        for byte in content.dropFirst() {
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 == 0 { parts.append(value); value = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    var integer: Int? {
        guard tag == 0x02, !content.isEmpty, content.count <= 8 else { return nil }
        return content.reduce(0) { $0 << 8 | Int($1) }
    }
}
