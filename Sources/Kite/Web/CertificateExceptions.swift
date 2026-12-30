import AppKit
import CryptoKit
import Security
import WebKit

/// "Visit this website anyway" for a site whose certificate isn't valid. The
/// user allows one host with the exact certificate it showed (its SHA-256),
/// until Kite quits; nothing is saved. Private windows keep their own list.
/// A site in this list is never shown as secure, and saved passwords aren't
/// filled on it.
@MainActor
enum CertificateExceptions {
    private static var allowed: [String: Set<Data>] = [:]

    private static func key(_ host: String, isPrivate: Bool) -> String {
        (isPrivate ? "p|" : "n|") + host.lowercased()
    }

    /// The certificate of a failed TLS load (WebKit puts the server's trust or
    /// chain into the error).
    static func leafFingerprint(of error: NSError) -> Data? {
        if let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
           CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID() {
            return leafFingerprint(value as! SecTrust)
        }
        if let chain = error.userInfo["NSErrorPeerCertificateChainKey"] as? [Any], let first = chain.first,
           CFGetTypeID(first as CFTypeRef) == SecCertificateGetTypeID() {
            return fingerprint(first as! SecCertificate)
        }
        return nil
    }

    static func leafFingerprint(_ trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        return fingerprint(leaf)
    }

    private static func fingerprint(_ certificate: SecCertificate) -> Data {
        Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }

    static func allow(host: String, fingerprint: Data, isPrivate: Bool) {
        allowed[key(host, isPrivate: isPrivate), default: []].insert(fingerprint)
    }

    /// The user chose to visit `host` anyway (any certificate) in this kind of window.
    static func isBypassed(host: String?, isPrivate: Bool) -> Bool {
        guard let host else { return false }
        return allowed[key(host, isPrivate: isPrivate)]?.isEmpty == false
    }

    /// For a server trust challenge: accept a trust the system rejects only when
    /// the user allowed exactly this certificate for this host.
    static func accepts(_ trust: SecTrust, host: String, isPrivate: Bool) -> Bool {
        guard let set = allowed[key(host, isPrivate: isPrivate)], !set.isEmpty,
              let print = leafFingerprint(trust) else { return false }
        return set.contains(print)
    }

    /// Certificate errors the user may click through (not TLS protocol failures).
    static func isCertificateError(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid: return true
        case NSURLErrorSecureConnectionFailed: return leafFingerprint(of: error) != nil
        default: return false
        }
    }

    /// Drops TLS exceptions recorded in private windows when the last private window closes.
    static func forgetPrivate() {
        allowed = allowed.filter { !$0.key.hasPrefix("p|") }
    }

    #if DEBUG
    static func reset() { allowed = [:] }
    #endif
}
