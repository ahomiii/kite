import CryptoKit
import Foundation
import Security

/// Checks a downloaded engine before Kite ever loads it (EngineInstaller). Runs off the main thread.
enum EngineVerifier {
    /// Ardia's Developer ID: an Apple-issued Developer ID Application certificate (the two Apple OIDs)
    /// of team U5L5T3NGVV. An ad hoc or self-signed framework, or one re-signed by anyone else, fails it.
    static let requirementText = "anchor apple generic"
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"\(EngineStore.ardiaTeamID)\""

    enum Failure: LocalizedError {
        case missing, unsigned(String), wrongSigner(String), damaged(String)
        var errorDescription: String? {
            switch self {
            case .missing: return "The download doesn’t contain Ardia’s engine."
            case .unsigned(let detail): return "The engine isn’t signed (\(detail))."
            case .wrongSigner(let detail): return "The engine isn’t signed by Ardia (\(detail)). Kite didn’t install it."
            case .damaged(let detail): return "The engine is damaged or was changed after Ardia signed it (\(detail)). Kite didn’t install it."
            }
        }
    }

    /// Verifies the framework at `framework` (a `.framework` folder): its whole signature, every nested
    /// helper app included, strictly, and the signer. Throws a `Failure` that says what is wrong.
    static func verifyFramework(at framework: URL) throws {
        guard FileManager.default.fileExists(atPath: framework.appendingPathComponent("Resources/Info.plist").path)
                || FileManager.default.fileExists(atPath: framework.appendingPathComponent("Versions/Current/Resources/Info.plist").path) else {
            throw Failure.missing
        }
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(framework as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw Failure.unsigned(message(status)) }
        var requirement: SecRequirement?
        status = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else { throw Failure.damaged("requirement \(message(status))") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var errors: Unmanaged<CFError>?
        status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &errors)
        let detail = errors?.takeRetainedValue().localizedDescription ?? message(status)
        switch status {
        case errSecSuccess: return
        case errSecCSUnsigned: throw Failure.unsigned(detail)
        case errSecCSReqFailed: throw Failure.wrongSigner(signerSummary(code) ?? detail)
        default: throw Failure.damaged(detail)
        }
    }

    /// The check before every load (EngineBundle): the framework's signature is Ardia's. Fast (a few ms):
    /// it checks the signed code directory, not every page of the 300 MB binary or every resource; the
    /// kernel checks each page against that code directory as it is loaded and kills a hardened Kite on
    /// a page that doesn't match. Needed because Kite carries `disable-library-validation` for the engine:
    /// without it, a library someone put in Kite's engine folder would load with any signature.
    static func verifyForLaunch(at framework: URL) throws {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(framework as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw Failure.unsigned(message(status)) }
        var requirement: SecRequirement?
        status = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else { throw Failure.damaged("requirement \(message(status))") }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSDoNotValidateExecutable)
        var errors: Unmanaged<CFError>?
        status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &errors)
        guard status != errSecSuccess else { return }
        let detail = errors?.takeRetainedValue().localizedDescription ?? message(status)
        if status == errSecCSReqFailed { throw Failure.wrongSigner(signerSummary(code) ?? detail) }
        if status == errSecCSUnsigned { throw Failure.unsigned(detail) }
        throw Failure.damaged(detail)
    }

    /// "Developer ID Application: … (TEAM)" or "ad hoc" for a refused framework, for the error text.
    private static func signerSummary(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        if let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certificates.first {
            return SecCertificateCopySubjectSummary(leaf) as String?
        }
        return "ad hoc signature"
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }

    /// The framework's Chromium version (its CFBundleShortVersionString), "" when unreadable.
    static func chromiumVersion(of framework: URL) -> String {
        for path in ["Resources/Info.plist", "Versions/Current/Resources/Info.plist"] {
            let url = framework.appendingPathComponent(path)
            if let plist = NSDictionary(contentsOf: url), let version = plist["CFBundleShortVersionString"] as? String {
                return version
            }
        }
        return ""
    }

    /// SHA-256 of a file, hex, read in 4 MB pieces.
    /// `progress`: the bytes hashed so far, after every chunk.
    static func sha256(of file: URL, progress: (@Sendable (Int64) -> Void)? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        var done: Int64 = 0
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            done += Int64(chunk.count)
            progress?(done)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
